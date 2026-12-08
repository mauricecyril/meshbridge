// Shared pieces for editing settings: a number field that shows the
// allowed range, the recommended value, a refusal for values out of range
// and a warning for allowed-but-risky ones (see core/setting_specs.dart).

import 'package:material_ui/material_ui.dart';

import '../core/setting_specs.dart';

/// A warning line: an amber icon and the text.
class SettingWarning extends StatelessWidget {
  final String text;
  const SettingWarning(this.text, {super.key});

  @override
  Widget build(BuildContext context) {
    final color = Colors.orange.shade800;
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.warning_amber, size: 18, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(text, style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color)),
          ),
        ],
      ),
    );
  }
}

/// Text field for a [NumberSetting]. Rebuilds itself as the person types so
/// the error or warning is always current.
class NumberSettingField extends StatelessWidget {
  final NumberSetting spec;
  final TextEditingController controller;
  final VoidCallback? onChanged;

  /// Overrides the spec's label (e.g. with the radio's name in the mode).
  final String? label;
  const NumberSettingField({super.key, required this.spec, required this.controller, this.onChanged, this.label});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final error = spec.check(value.text);
        final v = error == null ? spec.parse(value.text) : null;
        final warning = v == null ? null : spec.warning(v);
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                keyboardType: TextInputType.number,
                onChanged: (_) => onChanged?.call(),
                decoration: InputDecoration(
                  labelText: label ?? spec.label,
                  suffixText: spec.unit.isEmpty ? null : spec.unit,
                  helperText: spec.helperText,
                  helperMaxLines: 2,
                  errorText: error,
                  errorMaxLines: 2,
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(spec.help, style: Theme.of(context).textTheme.bodySmall),
              ),
              if (warning != null) SettingWarning(warning),
            ],
          ),
        );
      },
    );
  }
}

/// Text field for a tag. Shows the same rules as the board's firmware.
class TagSettingField extends StatelessWidget {
  final TagSetting spec;
  final TextEditingController controller;
  final String? Function(String)? extraCheck;
  const TagSettingField({super.key, required this.spec, required this.controller, this.extraCheck});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final t = value.text.trim();
        final error = TagSetting.check(t) ?? extraCheck?.call(t);
        final warning = error == null ? spec.warningFor(t) : null;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                maxLength: TagSetting.maxBytes,
                decoration: InputDecoration(
                  labelText: spec.label,
                  helperText: 'Recommended ${spec.recommended}. Also used to recognise and skip relayed text.',
                  helperMaxLines: 2,
                  errorText: error,
                  errorMaxLines: 2,
                ),
              ),
              if (warning != null) SettingWarning(warning),
            ],
          ),
        );
      },
    );
  }
}
