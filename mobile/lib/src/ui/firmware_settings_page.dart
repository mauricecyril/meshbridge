// Where firmware comes from. Most people never change this: the defaults
// point at the project's GitHub releases.

import 'package:material_ui/material_ui.dart';

import '../firmware/firmware_source.dart';
import '../service/settings_store.dart';

class FirmwareSettingsPage extends StatefulWidget {
  const FirmwareSettingsPage({super.key});

  @override
  State<FirmwareSettingsPage> createState() => _FirmwareSettingsPageState();
}

class _FirmwareSettingsPageState extends State<FirmwareSettingsPage> {
  final _settings = FirmwareSettings();
  final _repo = TextEditingController();
  final _tag = TextEditingController();
  final _token = TextEditingController();
  bool _hasToken = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    _repo.text = await _settings.repo() ?? '';
    _tag.text = await _settings.tag() ?? '';
    _hasToken = (await _settings.token())?.isNotEmpty ?? false;
    if (mounted) setState(() => _loaded = true);
  }

  @override
  void dispose() {
    _repo.dispose();
    _tag.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final repo = _repo.text.trim(), tag = _tag.text.trim(), token = _token.text.trim();
    if (repo.isNotEmpty && !isValidRepo(repo)) return _say('Repository must look like owner/name.');
    if (tag.isNotEmpty && !isValidTag(tag)) return _say('Release tag can only have letters, digits, ".", "_" and "-".');
    if (token.isNotEmpty && !RegExp(r'^[A-Za-z0-9_]{20,255}$').hasMatch(token)) {
      return _say('That does not look like a GitHub token.');
    }
    await _settings.saveRepo(repo);
    await _settings.saveTag(tag);
    if (token.isNotEmpty) await _settings.saveToken(token);
    _token.clear();
    _hasToken = (await _settings.token())?.isNotEmpty ?? false;
    if (!mounted) return;
    setState(() {});
    _say('Saved.');
  }

  Future<void> _forgetToken() async {
    await _settings.saveToken(null);
    if (!mounted) return;
    setState(() => _hasToken = false);
    _say('Token removed.');
  }

  void _say(String t) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t)));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Firmware settings')),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                const Text(
                  'Leave these empty to use the official releases. Change them only to use firmware from your own fork.',
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _repo,
                  decoration: const InputDecoration(
                    labelText: 'GitHub repository',
                    hintText: defaultFirmwareRepo,
                    border: OutlineInputBorder(),
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _tag,
                  decoration: const InputDecoration(
                    labelText: 'Release tag',
                    hintText: defaultFirmwareTag,
                    border: OutlineInputBorder(),
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 24),
                Text('Private repository', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 4),
                const Text(
                  'Only needed if the repository is private. Create a fine-grained token on GitHub with read-only '
                  '"Contents" access to that one repository. It is stored in the phone\'s secure keystore and only '
                  'sent to api.github.com.',
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _token,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: _hasToken ? 'Token saved (type to replace)' : 'Access token (optional)',
                    border: const OutlineInputBorder(),
                  ),
                ),
                if (_hasToken)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(onPressed: _forgetToken, child: const Text('Remove the saved token')),
                  ),
                const SizedBox(height: 16),
                FilledButton(onPressed: _save, child: const Text('Save')),
              ],
            ),
    );
  }
}
