// State and steps of the "Update firmware" screen: get the firmware, check
// it, send it to the bridge, wait for the restart, confirm. One update at a
// time; every step has a timeout and ends in done or failed with a
// plain-language message and what to do next.

import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import '../core/remote_proto.dart';
import '../firmware/esp_ota.dart';
import '../firmware/firmware_catalog.dart';
import '../firmware/firmware_source.dart';
import '../firmware/nrf_dfu.dart';
import 'remote_controller.dart';
import 'settings_store.dart';

enum UpdateStep {
  /// Nothing chosen yet.
  start,

  /// Downloading the catalog or the file, or reading a picked file.
  fetching,

  /// A file is ready and checked: the user can start.
  ready,

  /// Sending to the bridge (or its bootloader).
  sending,

  /// Waiting for the bridge to restart and reconnect.
  restarting,

  done,
  failed,
}

/// Firmware chosen for installation.
class ChosenFirmware {
  final Uint8List bytes;
  final String version;
  final String sha256;
  final Uint8List? signature;

  /// Where it came from, for the screen ("GitHub release …", "file …").
  final String source;
  final String note;
  const ChosenFirmware(this.bytes, this.version, this.sha256, this.signature, this.source, this.note);
}

class FirmwareUpdateController extends ChangeNotifier {
  final RemoteController remote;
  final FirmwareSettings settings;

  FirmwareUpdateController(this.remote, {FirmwareSettings? settings}) : settings = settings ?? FirmwareSettings();

  /// How long to wait for the bridge after the update: a little less than the
  /// 10 minutes it waits for us (OTA_CONFIRM_MINUTES).
  static const reconnectTimeout = Duration(minutes: 9);

  UpdateStep step = UpdateStep.start;
  String status = '';
  String? error;

  /// What to do after a failure, in plain words.
  String? recovery;
  double progress = 0;
  ChosenFirmware? chosen;
  FirmwareCatalog? catalog;

  /// The catalog's version is the one already on the bridge.
  bool upToDate = false;

  EspOtaUpdater? _esp;
  NrfDfuUpdater? _nrf;
  bool _disposed = false;

  /// An nRF52840 transfer that failed after the bridge restarted into its
  /// update mode: the board now waits there (it has no timeout), and the
  /// phone is no longer connected to the bridge, so "Send again" goes
  /// straight to the bootloader.
  _PendingDfu? _dfuRetry;
  bool get canResendDfu => step == UpdateStep.failed && _dfuRetry != null;

  RemoteHello? get hello => remote.hello;
  OtaMode get mode => hello?.otaMode ?? OtaMode.none;
  bool get busy => step == UpdateStep.fetching || step == UpdateStep.sending || step == UpdateStep.restarting;

  void _set(UpdateStep s, String text, {double? p}) {
    step = s;
    status = text;
    if (p != null) progress = p;
    if (!_disposed) notifyListeners();
  }

  void _fail(String message, {String? recovery}) {
    error = message;
    this.recovery = recovery;
    remote.updating = false;
    _set(UpdateStep.failed, message);
  }

  /// Goes back to the start (after done or failed).
  void reset() {
    if (busy) return;
    error = null;
    recovery = null;
    chosen = null;
    upToDate = false;
    progress = 0;
    _set(UpdateStep.start, '');
  }

  /// The key the bridge enforces (ESP32), or the key the app enforces for
  /// it (nRF52840): the one the bridge itself reported over the paired link.
  Future<Uint8List?> _bridgeKey() async {
    if (!remote.otaKeyKnown) {
      await remote.sendLine(RemoteCommand.otaKey());
      for (var i = 0; i < 30 && !remote.otaKeyKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    return remote.otaKey;
  }

  /// Downloads the newest firmware for this bridge from GitHub and checks it.
  Future<void> fetchLatest() async {
    final h = hello;
    if (busy || h == null || h.board == null || mode == OtaMode.none) return;
    error = null;
    recovery = null;
    upToDate = false;
    _set(UpdateStep.fetching, 'Looking for the newest firmware on GitHub…', p: 0);
    final repo = await settings.repo() ?? defaultFirmwareRepo;
    final tag = await settings.tag() ?? defaultFirmwareTag;
    final token = await settings.token();
    final GitHubFirmwareSource src;
    try {
      src = GitHubFirmwareSource(repo: repo, tag: tag, token: token);
    } on ArgumentError {
      _fail('The firmware source in Settings is not valid.', recovery: 'Open Firmware settings and fix it.');
      return;
    }
    try {
      final cat = catalog = await src.catalog();
      final board = cat.forBoard(h.board!);
      final file = board?.updateFile;
      if (board == null || file == null || board.update != mode) {
        _fail(
          'The newest release has no firmware for this board (${h.board}).',
          recovery: 'Use "Choose a file" with firmware you built yourself, or update over USB.',
        );
        return;
      }
      _set(UpdateStep.fetching, 'Downloading ${file.name}…');
      final bytes = await src.download(
        file.name,
        onProgress: (got) {
          progress = got / file.size;
          if (!_disposed) notifyListeners();
        },
      );
      final key = (h.signedOnly || mode == OtaMode.dfu) ? await _bridgeKey() : null;
      final check = checkFirmware(bytes: bytes, file: file, board: board.board, version: cat.version, bridgeKey: key);
      if (!check.ok) {
        _fail(check.message, recovery: 'Nothing was changed on the bridge.');
        return;
      }
      upToDate = cat.version == h.firmware;
      final note = !cat.signed
          ? '${check.message} This release is not signed: install it only if you trust where it comes from '
                '(Firmware settings shows the source).'
          : key == null && mode == OtaMode.dfu
          ? '${check.message} This bridge has no release key, so the signature was not checked.'
          : check.message;
      chosen = ChosenFirmware(bytes, cat.version, file.sha256, file.signature, 'GitHub release "$tag"', note);
      _set(
        UpdateStep.ready,
        upToDate ? 'The bridge already has this version.' : 'Version ${cat.version} is ready.',
        p: 0,
      );
    } on FirmwareSourceException catch (e) {
      _fail(e.message, recovery: 'Nothing was changed on the bridge.');
    } finally {
      src.close();
    }
  }

  /// Lets the user pick a firmware file on the phone.
  Future<void> pickFile() async {
    final h = hello;
    if (busy || h == null || mode == OtaMode.none) return;
    error = null;
    recovery = null;
    final List<PlatformFile> files;
    try {
      files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: [mode == OtaMode.esp ? 'bin' : 'zip'],
      );
    } catch (_) {
      _fail('Could not open the file picker.');
      return;
    }
    if (files.isEmpty) return;
    final f = files.first;
    _set(UpdateStep.fetching, 'Reading ${f.name}…', p: 0);
    final len = f.lengthSync() ?? await f.length();
    if (len == null || len <= 0 || len > maxFirmwareBytes) {
      _fail('That file is empty or too large to be bridge firmware.');
      return;
    }
    final Uint8List bytes;
    try {
      bytes = await f.readAsBytes();
    } catch (_) {
      _fail('Could not read that file.');
      return;
    }
    if (bytes.length != len) {
      _fail('Could not read that file completely.');
      return;
    }
    // Quick sanity checks; the bridge (or bootloader) checks it properly.
    if (mode == OtaMode.esp && (bytes.length < 32 || bytes[0] != 0xE9)) {
      _fail('That is not an ESP32 firmware image (.bin of the app, not the merged or bootloader file).');
      return;
    }
    if (mode == OtaMode.dfu && (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B)) {
      _fail('That is not a DFU package (.zip).');
      return;
    }
    // A file from the phone carries no signature. A bridge with a release
    // key would refuse it at the end (ESP32); for nRF52840 the app refuses.
    final key = (h.signedOnly || mode == OtaMode.dfu) ? await _bridgeKey() : null;
    if (h.signedOnly || key != null) {
      _fail(
        'This bridge only installs firmware signed with its release key, and a file from the phone is not signed.',
        recovery: 'Use "Newest from GitHub", or flash your own build over USB.',
      );
      return;
    }
    chosen = ChosenFirmware(
      bytes,
      'local',
      sha256Hex(bytes),
      null,
      'file "${f.name}"',
      'Not signed: only use firmware you built or trust.',
    );
    _set(UpdateStep.ready, '${f.name} is ready (${(bytes.length / 1024).round()} KB).', p: 0);
  }

  /// Sends the chosen firmware and sees the bridge through its restart.
  Future<void> install() async {
    final c = chosen;
    final h = hello;
    if (busy || c == null || h == null || !remote.connected) return;
    error = null;
    recovery = null;
    remote.updating = true;
    try {
      if (mode == OtaMode.esp) {
        await _installEsp(c, h);
      } else if (mode == OtaMode.dfu) {
        await _installNrf(c, h);
      }
    } finally {
      remote.updating = false;
      _esp = null;
      _nrf = null;
    }
  }

  Future<void> _installEsp(ChosenFirmware c, RemoteHello before) async {
    _set(UpdateStep.sending, 'Sending the firmware to the bridge…', p: 0);
    final esp = _esp = EspOtaUpdater(remote);
    try {
      await esp.run(
        image: c.bytes,
        sha256: c.sha256,
        version: c.version,
        signature: c.signature,
        onProgress: (f) {
          progress = f;
          if (!_disposed) notifyListeners();
        },
      );
    } on OtaException catch (e) {
      if (_needsOwner(e.bridgeMessage)) return;
      _fail(e.message, recovery: 'The bridge keeps its current firmware. Move the phone closer and try again.');
      return;
    }
    await _afterRestart(c, before, OtaMode.esp);
  }

  /// The bridge refused because nobody is at it ("err ota owner ..."): an
  /// update it can't check a signature for needs a hand on the board first.
  bool _needsOwner(String? bridgeMessage) {
    if (bridgeMessage == null || !bridgeMessage.startsWith('owner ')) return false;
    _fail(
      'For this update, the bridge needs you next to it.',
      recovery:
          'It can\'t check a signature on this firmware, so it only accepts it just after someone was at the board. '
          'Switch the bridge off and on (or hold its pair button for 1 second), wait until the app has '
          'reconnected, then tap Try again within 5 minutes. Firmware signed with a release key doesn\'t need this.',
    );
    return true;
  }

  Future<void> _installNrf(ChosenFirmware c, RemoteHello before) async {
    final bridgeId = remote.bridge?.id;
    if (bridgeId == null) return;
    final nrf = _nrf = NrfDfuUpdater();
    _set(UpdateStep.sending, 'Asking the bridge to start its update mode…', p: 0);
    final ok = Completer<bool>();
    String? refused;
    final sub = remote.lines.listen((l) {
      if (l is RemoteOk && l.command == 'ota' && l.sub == 'dfu' && !ok.isCompleted) ok.complete(true);
      if (l is RemoteError && l.command == 'ota' && !ok.isCompleted) {
        refused = l.message;
        ok.complete(false);
      }
    });
    try {
      if (!await remote.sendLine(RemoteCommand.otaDfu()) ||
          !await ok.future.timeout(const Duration(seconds: 10), onTimeout: () => false)) {
        if (_needsOwner(refused)) return;
        _fail('The bridge did not start its update mode.', recovery: 'Nothing was changed. Try again.');
        return;
      }
    } finally {
      await sub.cancel();
    }
    // The bridge restarts into its bootloader: stop reconnecting to it.
    await remote.disconnect();
    _dfuRetry = _PendingDfu(c, before, bridgeId);
    await Future<void>.delayed(const Duration(seconds: 2));
    await _sendToBootloader(nrf, _dfuRetry!);
  }

  /// Sends the package again to a board that waits in its update mode.
  Future<void> resendDfu() async {
    final p = _dfuRetry;
    if (busy || p == null) return;
    error = null;
    recovery = null;
    remote.updating = true;
    try {
      await _sendToBootloader(_nrf = NrfDfuUpdater(), p);
    } finally {
      remote.updating = false;
      _nrf = null;
    }
  }

  Future<void> _sendToBootloader(NrfDfuUpdater nrf, _PendingDfu p) async {
    try {
      _set(UpdateStep.sending, 'Looking for the bridge in update mode…', p: 0);
      final dfuId = await nrf.findBootloader(bridgeId: p.bridgeId);
      _set(UpdateStep.sending, 'Sending the firmware…', p: 0);
      await nrf.send(
        dfuId,
        p.firmware.bytes,
        onProgress: (f) {
          progress = f;
          if (!_disposed) notifyListeners();
        },
      );
    } on OtaException catch (e) {
      _fail(
        e.message,
        recovery:
            'The board waits in update mode: keep the phone near it and tap "Send again". If it was switched '
            'off in the meantime, it shows up as a USB drive when you connect it to a computer (double-tap '
            'reset if not): copy the .uf2 file for your board onto it.',
      );
      return;
    }
    _dfuRetry = null;
    await remote.connect();
    await _afterRestart(p.firmware, p.before, OtaMode.dfu);
  }

  /// Waits for the bridge to come back, then confirms the update (ESP32) and
  /// checks which version runs.
  Future<void> _afterRestart(ChosenFirmware c, RemoteHello before, OtaMode mode) async {
    _set(UpdateStep.restarting, 'The bridge is restarting with the new firmware…', p: 1);
    final status = Completer<RemoteOtaStatus>();
    RemoteHello? newHello;
    var sawDrop = false;
    void onState() {
      if (!remote.connected) sawDrop = true;
    }

    remote.addListener(onState);
    // Two things could leave us waiting while the bridge undoes the update:
    // the link gives up after a failed pairing (so it doesn't keep asking for
    // the passkey), and older firmware can lose the end of its long status,
    // where it says that the update needs confirming.
    final retry = Timer.periodic(const Duration(seconds: 5), (_) {
      if (remote.linkStopped) {
        unawaited(remote.connect());
      } else if (newHello != null && !status.isCompleted) {
        unawaited(remote.sendLine(RemoteCommand.otaStatus()));
      }
    });
    final sub = remote.lines.listen((l) {
      if (l is RemoteHello && (sawDrop || mode == OtaMode.dfu)) newHello = l;
      if (l is RemoteOtaStatus && newHello != null && !status.isCompleted) status.complete(l);
    });
    try {
      final st = await status.future.timeout(reconnectTimeout);
      final runs = newHello?.firmware ?? '?';
      if (st.unconfirmed) {
        if (!await remote.sendLine(RemoteCommand.otaConfirm())) {
          _fail(
            'Lost the connection before the update could be confirmed.',
            recovery:
                'Reconnect to the bridge within 10 minutes: the app confirms it then. Otherwise the bridge '
                'goes back to its previous firmware by itself.',
          );
          return;
        }
        _set(UpdateStep.done, 'Done. The bridge runs version $runs.');
        return;
      }
      if (mode == OtaMode.dfu || runs == c.version || (c.version == 'local' && runs != before.firmware)) {
        _set(UpdateStep.done, 'Done. The bridge runs version $runs.');
        return;
      }
      _fail(
        'The new firmware did not start, so the bridge went back to version $runs.',
        recovery: 'Nothing is lost: settings and pairings are kept. If it happens again, the firmware may not suit this board.',
      );
    } on TimeoutException {
      _fail(
        'The bridge did not reconnect after the update.',
        recovery:
            'Don\'t switch the bridge off: until the app or the bridge\'s button has confirmed the new firmware, any '
            'restart brings the old one back. Close and reopen this app and open the bridge board page; it confirms '
            'the update when it connects. If the bridge\'s screen says "New firmware", holding its button for 1 second '
            'keeps it too. Otherwise the bridge goes back to the previous firmware after 10 minutes.',
      );
    } finally {
      retry.cancel();
      remote.removeListener(onState);
      await sub.cancel();
    }
  }

  /// Stops a transfer in progress.
  Future<void> cancel() async {
    _esp?.cancel();
    await _nrf?.abort();
  }

  @override
  void dispose() {
    _disposed = true;
    _esp?.cancel();
    unawaited(_nrf?.abort());
    super.dispose();
  }
}

class _PendingDfu {
  final ChosenFirmware firmware;
  final RemoteHello before;
  final String bridgeId;
  const _PendingDfu(this.firmware, this.before, this.bridgeId);
}
