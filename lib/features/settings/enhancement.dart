import 'dart:io';
import 'dart:convert';
import 'package:path/path.dart' as p;
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/log.dart';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart'
    show selectFile, selectDirectory;
import 'package:venera_plus/foundation/image_enhancement/models.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'setting_components.dart';

/// The reader and settings observe the same user-initiated transfer.
class WaifuSetup extends StatelessWidget {
  const WaifuSetup({super.key}) : _completion = null;
  @visibleForTesting
  const WaifuSetup.withCompletion(
    Future<File> Function(CancelToken) completion, {
    super.key,
  }) : _completion = completion;
  final Future<File> Function(CancelToken)? _completion;
  static final _active = ValueNotifier<CancelToken?>(null);
  static String get _engine => appdata.settings['srEngine'] as String;
  static String get _key => EnhancementModels.executableKey(_engine);
  static bool get _available {
    final engine = _engine;
    return modelFamilies.containsKey(engine) &&
        appdata.settings[_key] == '' &&
        appdata.settings[EnhancementModels.modelsKey(engine)] == '';
  }

  static bool? _committed(String path, String engine) {
    try {
      final primary = File(p.join(App.dataPath, 'appdata.json'));
      if (!primary.existsSync()) return false;
      final data = jsonDecode(primary.readAsStringSync());
      return data['settings'][EnhancementModels.executableKey(engine)] == path;
    } catch (_) {
      // An unreadable primary is not evidence that the install is unreferenced.
      return null;
    }
  }

  static bool _referencesDirectory(Directory parent, dynamic settings) {
    for (final engine in modelFamilies.keys) {
      for (final key in [
        EnhancementModels.executableKey(engine),
        EnhancementModels.modelsKey(engine),
      ]) {
        final path = settings[key];
        if (path == null || path == '') continue;
        if (path is! String ||
            p.equals(path, parent.path) ||
            p.isWithin(parent.path, path)) {
          return true;
        }
      }
    }
    return false;
  }

  static void _discardUnselected(File exe, int generation, String engine) {
    final parent = exe.parent;
    final root = EnhancementModels.local.root;
    final programName = '$engine-ncnn-vulkan.exe';
    if (p.basename(exe.path) != programName ||
        !p.equals(parent.parent.path, root.path) ||
        !RegExp(
          '^' + RegExp.escape(engine) + r'-[0-9]+-[a-zA-Z0-9_]+$',
        ).hasMatch(p.basename(parent.path)) ||
        generation != appdata.dataWriteGeneration ||
        _referencesDirectory(parent, appdata.settings)) {
      return;
    }
    try {
      // Check the durable tool and model paths too. A queued save that was
      // corrected may have left its previous snapshot in the backup.
      for (final name in ['appdata.json', 'appdata.json.bak']) {
        final file = File(p.join(App.dataPath, name));
        if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          continue;
        }
        final data = jsonDecode(file.readAsStringSync());
        if (data is! Map ||
            data['settings'] is! Map ||
            _referencesDirectory(parent, data['settings'])) {
          return;
        }
      }
      if (FileSystemEntity.typeSync(parent.path, followLinks: false) ==
          FileSystemEntityType.directory) {
        parent.deleteSync(recursive: true);
      }
    } catch (error, stack) {
      Log.error('Unselected waifu2x installation', error, stack);
    }
  }

  Future<void> _install(BuildContext context) async {
    if (!_available || _active.value != null) return;
    final engine = _engine;
    final token = CancelToken();
    _active.value = token;
    void guardSelection() {
      if (!_available && !token.isCancelled) token.cancel();
    }

    appdata.settings.addListener(guardSelection);
    File? published;
    final startedAt = appdata.dataWriteGeneration;
    int? beforeActivation;
    try {
      final exe =
          await (_completion ??
              (engine == 'realcugan'
                  ? EnhancementModels.local.installRealcugan
                  : EnhancementModels.local.installWaifu2x))(token);
      published = exe;
      if (!_available || token.isCancelled) {
        if (_completion == null) _discardUnselected(exe, startedAt, engine);
        return;
      }
      appdata.settings.removeListener(guardSelection);
      // The adjacent models-cunet is auto-detected. A single local setting
      // change activates both files together and invalidates open readers.
      beforeActivation = appdata.dataWriteGeneration;
      appdata.settings[_key] = exe.path;
      await appdata.saveData(false);
    } catch (error, stack) {
      if (published != null) {
        if (_committed(published.path, engine) == true) {
          // saveData writes primary and projection independently. A failed
          // projection cannot roll back a durable device-local activation.
          Log.error('waifu2x settings projection', error, stack);
          return;
        }
        if (appdata.settings[_key] == published.path) {
          appdata.settings[_key] = '';
        }
        // A second snapshot may already contain the tentative path. Queue
        // the latest live settings behind it, including any manual changes.
        final expected = beforeActivation == null ? null : beforeActivation + 1;
        if (appdata.dataWriteGeneration != expected) {
          final correction = appdata.dataWriteGeneration + 1;
          try {
            await appdata.saveData(false);
            if (_committed(published.path, engine) == false &&
                _completion == null) {
              _discardUnselected(published, correction, engine);
            }
          } catch (repairError, repairStack) {
            Log.error('waifu2x rollback save', repairError, repairStack);
          }
        } else if (_completion == null && expected != null) {
          _discardUnselected(published, expected, engine);
        }
      }
      if (!token.isCancelled && context.mounted) {
        context.showMessage(
          message: error is FormatException
              ? 'Package verification failed. Please retry.'.tl
              : 'Could not set up the selected AI tool. Check your connection and storage, then retry.'
                    .tl,
        );
      }
    } finally {
      appdata.settings.removeListener(guardSelection);
      _active.value = null;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([appdata.settings, _active]),
    builder: (context, _) {
      if (!_available || !ExternalCliImageEnhancer.supported) {
        return const SizedBox.shrink();
      }
      final active = _active.value;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            (_engine == 'realcugan'
                    ? 'Official GitHub ZIP · Real-CUGAN 20220728 with SE, Pro and Nose models. Runs locally when enabled.'
                    : 'Official GitHub ZIP · 35.5 MB · waifu2x 20250915 + CUNet. Runs locally when enabled.')
                .tl,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          FilledButton.tonalIcon(
            icon: Icon(
              active == null ? Icons.download_outlined : Icons.cancel_outlined,
            ),
            label: Text(
              active == null
                  ? (_engine == 'realcugan'
                        ? 'Download and set up Real-CUGAN'.tl
                        : 'Download and set up waifu2x'.tl)
                  : 'Cancel download'.tl,
            ),
            onPressed: active == null
                ? () => _install(context)
                : () => active.cancel(),
          ),
        ],
      );
    },
  );
}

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
  late Future<bool> _ready;
  late (String, String, String) _observed;

  (String, String, String) _selection() {
    final engine = appdata.settings['srEngine'] as String;
    return (
      engine,
      appdata.settings[EnhancementModels.executableKey(engine)] as String,
      appdata.settings[EnhancementModels.modelsKey(engine)] as String,
    );
  }

  Future<bool> _check() async {
    try {
      await EnhancementModels.local.resolve(widget.preset);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    _observed = _selection();
    _ready = _check();
    appdata.settings.addListener(_settingsChanged);
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_settingsChanged);
    super.dispose();
  }

  @override
  void didUpdateWidget(EnhancementToolSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.preset != oldWidget.preset) _ready = _check();
  }

  void _settingsChanged() {
    final selection = _selection();
    if (mounted && selection != _observed) {
      _observed = selection;
      setState(() {
        _ready = _check();
      });
    }
  }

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
        if (ExternalCliImageEnhancer.supported) ...[
          FutureBuilder<bool>(
            future: _ready,
            builder: (context, snapshot) => Text(
              snapshot.connectionState != ConnectionState.done
                  ? 'Checking AI tools…'.tl
                  : snapshot.data == true
                  ? 'AI tools configured'.tl
                  : 'AI tools not configured. The original stays visible.'.tl,
              textAlign: TextAlign.center,
            ),
          ),
          const WaifuSetup(),
        ],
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
