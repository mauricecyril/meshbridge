// Persists the user's choices with shared_preferences.
//
// Stored: the radios' BLE identifiers and display names (MeshCore, Meshtastic
// and, for Meshtastic-to-Meshtastic mode, Meshtastic radio B), the bridge
// settings, whether the bridge was running (to resume after the system
// restarts the app), which ESP32 bridge board the phone controls, and where
// firmware updates come from. No keys, PSKs, PINs, passkeys or message text
// are ever stored here (an optional GitHub token for firmware downloads goes
// to the system keystore, see FirmwareSettings).

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/bridge_core.dart';

class SavedRadio {
  final String id;
  final String name;
  const SavedRadio(this.id, this.name);
}

class SettingsStore {
  static const _kMeshtasticId = 'mt_id', _kMeshtasticName = 'mt_name';
  static const _kMeshcoreId = 'mc_id', _kMeshcoreName = 'mc_name';
  static const _kMeshtasticBId = 'mtb_id', _kMeshtasticBName = 'mtb_name';
  static const _kConfig = 'config', _kRunning = 'running';
  static const _kRemoteId = 'rb_id', _kRemoteName = 'rb_name';

  // Created on first use so tests can substitute the whole store.
  late final SharedPreferencesAsync _prefs = SharedPreferencesAsync();

  Future<SavedRadio?> _radio(String idKey, String nameKey) async {
    final id = await _prefs.getString(idKey);
    if (id == null || id.isEmpty) return null;
    return SavedRadio(id, await _prefs.getString(nameKey) ?? '');
  }

  Future<void> _saveRadio(String idKey, String nameKey, SavedRadio r) async {
    await _prefs.setString(idKey, r.id);
    await _prefs.setString(nameKey, r.name);
  }

  Future<SavedRadio?> meshtastic() => _radio(_kMeshtasticId, _kMeshtasticName);
  Future<SavedRadio?> meshcore() => _radio(_kMeshcoreId, _kMeshcoreName);
  Future<void> saveMeshtastic(SavedRadio r) => _saveRadio(_kMeshtasticId, _kMeshtasticName, r);
  Future<void> saveMeshcore(SavedRadio r) => _saveRadio(_kMeshcoreId, _kMeshcoreName, r);

  /// Meshtastic radio B (Meshtastic-to-Meshtastic mode).
  Future<SavedRadio?> meshtasticB() => _radio(_kMeshtasticBId, _kMeshtasticBName);
  Future<void> saveMeshtasticB(SavedRadio r) => _saveRadio(_kMeshtasticBId, _kMeshtasticBName, r);

  /// The ESP32 bridge board controlled from the "ESP32 bridge" screen.
  Future<SavedRadio?> remoteBridge() => _radio(_kRemoteId, _kRemoteName);
  Future<void> saveRemoteBridge(SavedRadio r) => _saveRadio(_kRemoteId, _kRemoteName, r);

  Future<BridgeConfig> config() async {
    final raw = await _prefs.getString(_kConfig);
    if (raw == null) return const BridgeConfig();
    try {
      final j = jsonDecode(raw);
      if (j is Map<String, Object?>) return BridgeConfig.fromJson(j);
    } on FormatException {
      // Corrupt value: fall back to defaults.
    }
    return const BridgeConfig();
  }

  Future<void> saveConfig(BridgeConfig c) => _prefs.setString(_kConfig, jsonEncode(c.toJson()));

  Future<bool> wasRunning() async => await _prefs.getBool(_kRunning) ?? false;
  Future<void> setRunning(bool v) => _prefs.setBool(_kRunning, v);
}

/// Where the app downloads bridge firmware from (Firmware settings). The
/// repository and release tag are plain settings; the optional GitHub access
/// token (for a private repository) is kept in the system keystore
/// (Android Keystore / iOS Keychain), never in plain preferences.
class FirmwareSettings {
  static const _kRepo = 'fw_repo', _kTag = 'fw_tag', _kToken = 'fw_github_token';

  late final SharedPreferencesAsync _prefs = SharedPreferencesAsync();
  final FlutterSecureStorage _secure;

  FirmwareSettings({FlutterSecureStorage? secure}) : _secure = secure ?? const FlutterSecureStorage();

  Future<String?> repo() => _prefs.getString(_kRepo);
  Future<String?> tag() => _prefs.getString(_kTag);
  Future<void> saveRepo(String? v) => v == null || v.isEmpty ? _prefs.remove(_kRepo) : _prefs.setString(_kRepo, v);
  Future<void> saveTag(String? v) => v == null || v.isEmpty ? _prefs.remove(_kTag) : _prefs.setString(_kTag, v);

  Future<String?> token() async {
    try {
      return await _secure.read(key: _kToken);
    } catch (_) {
      return null; // keystore unavailable or reset: behave as "no token"
    }
  }

  Future<void> saveToken(String? v) async {
    if (v == null || v.isEmpty) {
      await _secure.delete(key: _kToken);
    } else {
      await _secure.write(key: _kToken, value: v);
    }
  }
}
