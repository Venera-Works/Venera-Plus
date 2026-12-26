import 'dart:io';

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart'
    show selectFile, selectDirectory;
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'setting_components.dart';

/// Local-only paths are deliberately outside the comic/device override maps.
class EnhancementToolSettings extends StatefulWidget {
  const EnhancementToolSettings({
    super.key,
    required this.changed,
    required this.preset,
    this.importPackage,
  });
  final ComicPreset preset;
  final Future<Directory?> Function(String engine, ComicPreset preset)?
  importPackage;
  final ValueChanged<String>? changed;

  @override
  State<EnhancementToolSettings> createState() =>
      _EnhancementToolSettingsState();
}

class _EnhancementToolSettingsState extends State<EnhancementToolSettings> {
  bool _importing = false;
  final _versions = <String, int>{};
  int _advance(String key) =>
      _versions.update(key, (n) => n + 1, ifAbsent: () => 1);

  Future<void> _save(String key, String value) async {
    appdata.settings[key] = value;
    setState(() {});
    widget.changed?.call(key);
    await appdata.saveData();
  }

  Future<void> _edit(String key, String title, bool folder) async {
    final engine = appdata.settings['srEngine'] as String;
    if (folder) _advance(key);
    final value = await showDialog<String>(
      context: context,
      builder: (_) => _PathDialog(
        title: title,
        initial: appdata.settings[key],
        folder: folder,
      ),
    );
    if (value == null || !mounted) return;
    if (folder && value.isNotEmpty) {
      try {
        checkWeights(engine, Directory(value).path, widget.preset);
      } catch (error) {
        _modelError(error);
        return;
      }
    }
    if (folder) _advance(key);
    await _save(key, value);
  }

  void _modelError(Object error) {
    if (!mounted) return;
    context.showMessage(
      message: switch (error) {
        EnhancementIssue.family =>
          'Select exactly one model family for this engine'.tl,
        EnhancementIssue.preset =>
          'This model family does not support this preset'.tl,
        EnhancementIssue.missingModel =>
          'Missing 2× weights for this preset'.tl,
        _ => 'Import failed. Check the ZIP, model pairs and SHA-256.'.tl,
      },
    );
  }

  Future<Directory?> _pickPackage(String engine, ComicPreset preset) async {
    final zip = await selectFile(ext: ['zip']);
    if (zip == null || !mounted) return null;
    final digest = await showDialog<String>(
      context: context,
      builder: (_) => _PathDialog(
        title: 'Trusted SHA-256 of the model ZIP'.tl,
        initial: '',
      ),
    );
    if (digest == null || !mounted) return null;
    return EnhancementModels.local.importZip(
      File(zip.path),
      digest,
      engine: engine,
      preset: preset,
    );
  }

  Future<void> _import(String key) async {
    final engine = appdata.settings['srEngine'] as String;
    final version = _advance(key);
    final before = appdata.settings[key];
    setState(() => _importing = true);
    try {
      final dir = await (widget.importPackage ?? _pickPackage)(
        engine,
        widget.preset,
      );
      if (mounted &&
          dir != null &&
          version == _versions[key] &&
          appdata.settings[key] == before) {
        await _save(key, dir.path);
      }
    } catch (error) {
      if (version == _versions[key]) _modelError(error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final engine = appdata.settings['srEngine'] as String;
    final modelKey = EnhancementModels.modelsKey(engine);
    Widget pathTile(String title, String key, bool folder) {
      final value = appdata.settings[key] as String;
      return ListTile(
        title: Text(title),
        subtitle: Text(
          value.isEmpty
              ? 'Auto-detect in @folder'.tlParams({
                  'folder': EnhancementModels.local.root.path,
                })
              : value,
        ),
        trailing: const Icon(Icons.edit_outlined),
        onTap: () => _edit(key, title, folder),
      );
    }

    return Column(
      children: [
        SelectSetting(
          title: 'Local AI engine'.tl,
          settingKey: 'srEngine',
          optionTranslation: const {
            'waifu2x': 'waifu2x',
            'realcugan': 'Real-CUGAN',
          },
          onChanged: () {
            setState(() {});
            widget.changed?.call('srEngine');
          },
        ),
        pathTile(
          'Trusted executable (.exe)'.tl,
          EnhancementModels.executableKey(engine),
          false,
        ),
        pathTile('Model folder (optional)'.tl, modelKey, true),
        ListTile(
          title: Text('Import model ZIP'.tl),
          subtitle: Text(
            'Only matching .param and .bin files. Verify the SHA-256 with the publisher.'
                .tl,
          ),
          trailing: _importing
              ? const CircularProgressIndicator()
              : const Icon(Icons.file_open_outlined),
          onTap: _importing ? null : () => _import(modelKey),
        ),
      ],
    );
  }
}

class _PathDialog extends StatefulWidget {
  const _PathDialog({required this.title, required this.initial, this.folder});
  final String title;
  final String initial;
  final bool? folder;
  @override
  State<_PathDialog> createState() => _PathDialogState();
}

class _PathDialogState extends State<_PathDialog> {
  late final controller = TextEditingController(text: widget.initial);
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: SizedBox(
      width: 460,
      child: TextField(
        controller: controller,
        autofocus: true,
        decoration: InputDecoration(
          hintText: widget.folder == null
              ? 'SHA-256'
              : 'Leave blank for auto-detection'.tl,
          suffixIcon: widget.folder == null
              ? null
              : IconButton(
                  icon: const Icon(Icons.folder_open),
                  tooltip: 'Browse'.tl,
                  onPressed: () async {
                    final path = widget.folder!
                        ? await selectDirectory()
                        : (await selectFile(ext: ['exe']))?.path;
                    if (mounted && path != null) controller.text = path;
                  },
                ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: Text('Cancel'.tl),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, controller.text.trim()),
        child: Text('Confirm'.tl),
      ),
    ],
  );
}
