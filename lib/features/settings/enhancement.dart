import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/file_system.dart'
    show bytesToReadableString;
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/image_enhancement/managed_install.dart';
import 'package:venera_plus/foundation/image_enhancement/model_archive.dart';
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

String get _selected => SrEngines.selected;

String _packageSize(String engine) =>
    '${(ModelRelease.current(engine).length / 1000000).toStringAsFixed(1)} MB';

typedef _Selection = ({String engine, String exe, String models});
_Selection _selection(String engine) => (
  engine: _selected,
  exe: appdata.settings[EnhancementModels.executableKey(engine)] as String,
  models: appdata.settings[EnhancementModels.modelsKey(engine)] as String,
);

ManagedInstall? _managed(String engine, _Selection selection) =>
    selection.exe.isEmpty
    ? null
    : ManagedInstall.open(
        EnhancementModels.local.root,
        File(selection.exe),
        engine,
      );

/// 只回滚本次仍在生效的改动，不覆盖等待保存时用户做出的其他选择。
Future<void> _saveSettings(
  Map<String, String> updates, {
  bool sync = false,
}) async {
  final previous = {for (final key in updates.keys) key: appdata.settings[key]};
  for (final entry in updates.entries) {
    if (entry.value != previous[entry.key]) {
      appdata.settings[entry.key] = entry.value;
    }
  }
  final expected = appdata.dataWriteGeneration + 1;
  try {
    await appdata.saveData(sync);
  } catch (error, stack) {
    // 主文件和同步投影分别写入。主文件已提交时保留本机选择。
    try {
      final primary = File(p.join(App.dataPath, 'appdata.json'));
      final data = jsonDecode(primary.readAsStringSync())['settings'];
      if (data is Map &&
          updates.entries.every((e) {
            final value =
                data[e.key] ??
                (e.key == 'srEngine' ? SrEngines.defaultEngine : '');
            return value == e.value;
          })) {
        Log.error('AI settings projection', error, stack);
        return;
      }
    } catch (_) {
      // 无法读取主文件时不视为已提交。
    }
    for (final entry in updates.entries) {
      if (appdata.settings[entry.key] == entry.value &&
          previous[entry.key] != entry.value) {
        appdata.settings[entry.key] = previous[entry.key];
      }
    }
    if (appdata.dataWriteGeneration != expected) {
      try {
        await appdata.saveData(false);
      } catch (repairError, repairStack) {
        Log.error('AI settings rollback', repairError, repairStack);
      }
    }
    rethrow;
  }
}

final _transfer = _SetupTransfer();

/// 阅读器和设置页共享同一个用户主动发起的操作，关闭面板不影响传输。
class _SetupTransfer extends ChangeNotifier {
  String? engine;
  CancelToken? token;
  int received = 0;
  int speed = 0;
  ({String engine, String message})? failure;
  bool get busy => engine != null;

  Future<void> install(
    BuildContext context,
    String target,
    ComicPreset preset,
    String? family, {
    Future<File> Function(CancelToken)? completion,
  }) async {
    if (busy) return;
    final before = _selection(target);
    final old = _managed(target, before);
    if (before.models.isNotEmpty || (before.exe.isNotEmpty && old == null)) {
      var confirmed = false;
      await showConfirmDialog(
        context: context,
        title: 'Replace manual paths?'.tl,
        content:
            'Use the official package instead? Your local files will be kept.'
                .tl,
        onConfirm: () => confirmed = true,
      );
      if (!confirmed ||
          !context.mounted ||
          busy ||
          before != _selection(target)) {
        return;
      }
    }
    final cancellation = CancelToken();
    engine = target;
    token = cancellation;
    received = speed = 0;
    failure = null;
    notifyListeners();
    void guard() {
      if (_selection(target) != before && !cancellation.isCancelled) {
        cancellation.cancel();
      }
    }

    appdata.settings.addListener(guard);
    final watch = Stopwatch()..start();
    var last = 0;
    void progress(int bytes) {
      final now = watch.elapsedMilliseconds;
      if (now - last < 250 && bytes != ModelRelease.current(target).length) {
        return;
      }
      speed = (bytes - received) * 1000 ~/ (now - last).clamp(1, now + 1);
      received = bytes;
      last = now;
      notifyListeners();
    }

    File? published;
    var saved = false;
    try {
      if (family != null) {
        modelWeight(target, family, preset);
      }
      final exe = await (completion != null
          ? completion(cancellation)
          : EnhancementModels.local.install(
              target,
              cancellation,
              progress: progress,
            ));
      published = exe;
      if (cancellation.isCancelled || _selection(target) != before) return;
      appdata.settings.removeListener(guard);
      token = null;
      notifyListeners();
      await _saveSettings({
        EnhancementModels.executableKey(target): exe.path,
        EnhancementModels.modelsKey(target): '',
        'srEngine': target,
      });
      saved = true;
      if (before.models.isEmpty && old != null) await old.remove();
    } catch (error, stack) {
      if (!cancellation.isCancelled) {
        Log.error('AI tool setup', error, stack);
        failure = (
          engine: target,
          message: switch (error) {
            FormatException() => 'Package verification failed. Please retry.',
            EnhancementIssue.preset || EnhancementIssue.family =>
              'This model family does not support this preset',
            _ when published != null => 'Could not save AI tool settings.',
            _ =>
              'Could not set up the selected AI tool. Check your connection and storage, then retry.',
          },
        );
      }
    } finally {
      appdata.settings.removeListener(guard);
      if (!saved && published != null && completion == null) {
        await ManagedInstall.open(
          EnhancementModels.local.root,
          published,
          target,
        )?.remove();
      }
      engine = null;
      token = null;
      notifyListeners();
    }
  }

  Future<void> change(
    BuildContext context,
    String target, {
    bool remove = false,
  }) async {
    if (busy) return;
    ManagedInstall? old;
    if (remove) {
      final before = _selection(target);
      if (before.models.isEmpty) old = _managed(target, before);
      final params = {'engine': SrEngines.name(target)};
      var confirmed = false;
      await showConfirmDialog(
        context: context,
        title: old != null
            ? 'Uninstall @engine?'.tlParams(params)
            : 'Disconnect @engine?'.tlParams(params),
        content: old != null
            ? 'Only verified app-installed files will be removed. Files referenced by a backup will be kept until it expires.'
                  .tl
            : 'Your local files will be kept.'.tl,
        onConfirm: () => confirmed = true,
      );
      if (!confirmed ||
          !context.mounted ||
          busy ||
          _selection(target) != before) {
        return;
      }
    }
    engine = target;
    failure = null;
    notifyListeners();
    try {
      await _saveSettings({
        if (remove) ...{
          EnhancementModels.executableKey(target): '',
          EnhancementModels.modelsKey(target): '',
        } else
          'srEngine': target,
      });
      if (remove && old != null && !await old.remove() && context.mounted) {
        context.showMessage(
          message: 'Files still in use or referenced by a backup were kept.'.tl,
        );
      }
    } catch (error, stack) {
      Log.error('AI tool settings', error, stack);
      if (context.mounted) {
        context.showMessage(message: 'Could not save AI tool settings.'.tl);
      }
    } finally {
      engine = null;
      notifyListeners();
    }
  }
}

class _Progress extends StatelessWidget {
  const _Progress(this.engine);
  final String engine;

  @override
  Widget build(BuildContext context) {
    final token = _transfer.token;
    if (token == null) return const LinearProgressIndicator();
    final fraction = _transfer.received / ModelRelease.current(engine).length;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        LinearProgressIndicator(value: fraction),
        Text(
          fraction == 1
              ? 'Verifying package…'.tl
              : '${(fraction * 100).toStringAsFixed(1)}% · ${bytesToReadableString(_transfer.speed)}/s',
        ),
        TextButton.icon(
          onPressed: () => token.cancel(),
          icon: const Icon(Icons.cancel_outlined),
          label: Text('Cancel download'.tl),
        ),
      ],
    );
  }
}

class BuiltInModelPicker extends StatelessWidget {
  const BuiltInModelPicker({super.key});

  @override
  Widget build(BuildContext context) => PopUpWidgetScaffold(
    title: SettingEntry.srEngine.title,
    body: SingleChildScrollView(
      child: ListenableBuilder(
        listenable: Listenable.merge([appdata.settings, _transfer]),
        builder: (context, _) {
          final selectedEngine = _selected;
          return RadioGroup<String>(
            groupValue: selectedEngine,
            onChanged: (id) {
              if (id != null && id != selectedEngine) {
                unawaited(_transfer.change(context, id));
              }
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Text(
                    'No download needed. One model applies to all comics on this device. Choose Scan restoration to reduce noise with any model.'
                        .tl,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                if (_transfer.token != null) _Progress(_transfer.engine!),
                for (final id in SrEngines.builtIn)
                  RadioListTile<String>(
                    value: id,
                    enabled: !_transfer.busy,
                    selected: id == selectedEngine,
                    title: Text(SrEngines.name(id)),
                    subtitle: Text(switch (id) {
                      'anime4k' => 'Lightweight and fast'.tl,
                      'anime4kL' => 'RGB processing for color detail'.tl,
                      'acnet4' => 'Luminance processing for line art'.tl,
                      'acnet8' => 'Deeper network for fine detail'.tl,
                      _ => throw ArgumentError.value(id),
                    }),
                  ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class WaifuSetup extends StatelessWidget {
  const WaifuSetup({
    super.key,
    this.preset = ComicPreset.mangaLine,
    this.family,
    this.waifuFamily,
  }) : _completion = null;
  @visibleForTesting
  const WaifuSetup.withCompletion(
    Future<File> Function(CancelToken) completion, {
    super.key,
  }) : _completion = completion,
       preset = ComicPreset.mangaLine,
       family = null,
       waifuFamily = null;
  final Future<File> Function(CancelToken)? _completion;
  final ComicPreset preset;
  final String? family;
  final String? waifuFamily;

  @override
  Widget build(BuildContext context) {
    if (!ExternalCliImageEnhancer.supported) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([appdata.settings, _transfer]),
      builder: (context, _) {
        final target = _selected;
        if (!modelFamilies.containsKey(target)) return const SizedBox.shrink();
        final selection = _selection(target);
        final other = target == 'waifu2x' ? 'realcugan' : 'waifu2x';
        final targetFamily = target == 'waifu2x' ? waifuFamily : family;
        final active = _transfer.engine;
        if (active != null) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [Text(SrEngines.name(active)), _Progress(active)],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_transfer.failure?.engine == target)
              Text(_transfer.failure!.message.tl),
            if (selection.exe.isEmpty && selection.models.isEmpty) ...[
              Text(
                (target == 'realcugan'
                        ? 'Official GitHub ZIP · @size · Real-CUGAN 20220728 with SE, Pro and Nose models. Runs locally when enabled.'
                        : 'Official GitHub ZIP · @size · waifu2x 20250915 with CUNet, UpConv Anime and UpConv Photo. Runs locally when enabled.')
                    .tlParams({'size': _packageSize(target)}),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.download_outlined),
                label: Text(
                  target == 'realcugan'
                      ? 'Download and set up Real-CUGAN'.tl
                      : 'Download and set up waifu2x'.tl,
                ),
                onPressed: () => _transfer.install(
                  context,
                  target,
                  preset,
                  targetFamily,
                  completion: _completion,
                ),
              ),
            ] else ...[
              TextButton.icon(
                icon: const Icon(Icons.build_outlined),
                label: Text('Repair or reinstall'.tl),
                onPressed: () => _transfer.install(
                  context,
                  target,
                  preset,
                  targetFamily,
                  completion: _completion,
                ),
              ),
            ],
            TextButton(
              onPressed: () =>
                  _transfer.change(context, SrEngines.defaultEngine),
              child: Text(
                'Use @engine'.tlParams({
                  'engine': SrEngines.name(SrEngines.defaultEngine),
                }),
              ),
            ),
            _ToolStatus(
              engine: other,
              preset: preset,
              family: other == 'waifu2x' ? waifuFamily : family,
              selection: _selection(other),
              builder: (context, issue) => issue == null
                  ? TextButton(
                      onPressed: () => _transfer.change(context, other),
                      child: Text(
                        'Use @engine'.tlParams({
                          'engine': SrEngines.name(other),
                        }),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        );
      },
    );
  }
}

/// 仅在路径、模型族或预设变化时重新检查，避免下载进度刷新导致重复读取模型。
class _ToolStatus extends StatefulWidget {
  const _ToolStatus({
    required this.engine,
    required this.preset,
    required this.family,
    required this.selection,
    required this.builder,
  });
  final String engine;
  final ComicPreset preset;
  final String? family;
  final _Selection selection;
  final Widget Function(BuildContext, EnhancementIssue?) builder;

  @override
  State<_ToolStatus> createState() => _ToolStatusState();
}

class _ToolStatusState extends State<_ToolStatus> {
  Future<EnhancementIssue?> _check() => EnhancementModels.local.inspect(
    widget.engine,
    widget.preset,
    widget.family,
  );
  late Future<EnhancementIssue?> _status = _check();

  @override
  void didUpdateWidget(_ToolStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.engine != oldWidget.engine ||
        widget.selection.exe != oldWidget.selection.exe ||
        widget.selection.models != oldWidget.selection.models ||
        widget.family != oldWidget.family ||
        widget.preset != oldWidget.preset) {
      _status = _check();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<EnhancementIssue?>(
    future: _status,
    builder: (context, snapshot) => widget.builder(
      context,
      snapshot.connectionState != ConnectionState.done
          ? EnhancementIssue.unavailable
          : snapshot.hasError
          ? EnhancementIssue.invalid
          : snapshot.data,
    ),
  );
}

/// 本机路径不参与漫画和设备的覆盖设置。
class EnhancementToolSettings extends StatefulWidget {
  const EnhancementToolSettings({
    super.key,
    required this.changed,
    required this.preset,
    this.family,
    this.waifuFamily,
    this.enabled = true,
    this.importPackage,
  });
  final bool enabled;
  final ComicPreset preset;
  final String? family;
  final String? waifuFamily;
  final Future<Directory?> Function(String engine, ComicPreset preset)?
  importPackage;
  final ValueChanged<String>? changed;

  @override
  State<EnhancementToolSettings> createState() =>
      _EnhancementToolSettingsState();
}

class _EnhancementToolSettingsState extends State<EnhancementToolSettings> {
  bool _importing = false;
  late String _editing = modelFamilies.containsKey(_selected)
      ? _selected
      : modelFamilies.keys.first;
  late Map<String, String> _observed;
  final _owned = <String, bool>{};

  bool _isManaged(String engine) => _owned.putIfAbsent(
    engine,
    () => _managed(engine, _selection(engine)) != null,
  );
  final _versions = <String, int>{};
  int _advance(String key) =>
      _versions.update(key, (n) => n + 1, ifAbsent: () => 1);

  Map<String, String> _paths() => {
    'srEngine': _selected,
    for (final engine in modelFamilies.keys) ...{
      EnhancementModels.executableKey(engine): _selection(engine).exe,
      EnhancementModels.modelsKey(engine): _selection(engine).models,
    },
  };

  @override
  void initState() {
    super.initState();
    _observed = _paths();
    appdata.settings.addListener(_settingsChanged);
    if (ExternalCliImageEnhancer.supported) {
      unawaited(ManagedInstall.cleanPending(EnhancementModels.local.root));
    }
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_settingsChanged);
    super.dispose();
  }

  void _settingsChanged() {
    final next = _paths();
    final changed = next.keys
        .where((key) => next[key] != _observed[key])
        .toList();
    if (changed.isEmpty) return;
    _owned.clear();
    setState(() => _observed = next);
    for (final key in changed) {
      widget.changed?.call(key);
    }
  }

  Future<void> _save(String key, String value) async {
    try {
      await _saveSettings({key: value}, sync: true);
    } catch (error, stack) {
      Log.error('AI tool manual settings', error, stack);
      if (mounted) {
        context.showMessage(message: 'Could not save AI tool settings.'.tl);
      }
    }
  }

  Future<void> _edit(String key, String title, bool folder) async {
    final engine = _editing;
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
    final engine = _editing;
    final version = _advance(key);
    final before = _selection(engine);
    setState(() => _importing = true);
    try {
      final dir = await (widget.importPackage ?? _pickPackage)(
        engine,
        widget.preset,
      );
      if (mounted &&
          dir != null &&
          version == _versions[key] &&
          engine == _editing &&
          _selection(engine) == before) {
        await _save(key, dir.path);
      }
    } catch (error) {
      if (version == _versions[key]) _modelError(error);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Widget _tool(String engine) {
    final selection = _selection(engine);
    final family = engine == 'waifu2x' ? widget.waifuFamily : widget.family;
    return _ToolStatus(
      engine: engine,
      preset: widget.preset,
      family: family,
      selection: selection,
      builder: (context, issue) {
        final checking = issue == EnhancementIssue.unavailable;
        final configured =
            selection.exe.isNotEmpty || selection.models.isNotEmpty;
        final empty = !configured && issue == EnhancementIssue.missingTool;
        final managed = selection.models.isEmpty && _isManaged(engine);
        final ready = issue == null;
        final incompatible = issue == EnhancementIssue.preset;
        final name = SrEngines.name(engine);
        final status = checking
            ? 'Checking AI tools…'.tl
            : ready
            ? (engine == _selected
                  ? (widget.enabled ? 'In use'.tl : 'Selected'.tl)
                  : 'Installed'.tl)
            : incompatible
            ? 'This model family does not support this preset'.tl
            : empty
            ? 'Not configured'.tl
            : 'Damaged'.tl;
        final failed = _transfer.failure?.engine == engine;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 12,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(name, style: Theme.of(context).textTheme.titleMedium),
                  Text(
                    status,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: ready && engine == _selected
                          ? Theme.of(context).colorScheme.primary
                          : null,
                    ),
                  ),
                ],
              ),
              Text(
                (engine == 'waifu2x'
                        ? 'Official package · CUNet, UpConv Anime and UpConv Photo · @size'
                        : 'SE, Pro, Nose · Color comics and scans · @size')
                    .tlParams({'size': _packageSize(engine)}),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (!ready && !checking && engine == _selected && widget.enabled)
                Text(
                  'AI tools not configured. The original stays visible.'.tl,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              if (_transfer.engine == engine)
                _Progress(engine)
              else if (!checking) ...[
                if (failed)
                  Text(
                    _transfer.failure!.message.tl,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (ready && engine != _selected)
                      FilledButton.tonal(
                        onPressed: _transfer.busy
                            ? null
                            : () => _transfer.change(context, engine),
                        child: Text('Use @engine'.tlParams({'engine': name})),
                      ),
                    if (empty)
                      FilledButton.tonalIcon(
                        icon: const Icon(Icons.download_outlined),
                        onPressed: _transfer.busy
                            ? null
                            : () => _transfer.install(
                                context,
                                engine,
                                widget.preset,
                                family,
                              ),
                        label: Text(
                          failed
                              ? 'Retry'.tl
                              : widget.enabled
                              ? 'Download and enable'.tl
                              : 'Download'.tl,
                        ),
                      )
                    else if (!incompatible)
                      TextButton.icon(
                        icon: const Icon(Icons.build_outlined),
                        onPressed: _transfer.busy
                            ? null
                            : () => _transfer.install(
                                context,
                                engine,
                                widget.preset,
                                family,
                              ),
                        label: Text(
                          failed ? 'Retry'.tl : 'Repair or reinstall'.tl,
                        ),
                      ),
                    if (configured)
                      TextButton(
                        onPressed: _transfer.busy
                            ? null
                            : () => _transfer.change(
                                context,
                                engine,
                                remove: true,
                              ),
                        child: Text(
                          managed ? 'Uninstall'.tl : 'Remove configuration'.tl,
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final engine = _editing;
    final selection = _selection(engine);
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

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (ExternalCliImageEnhancer.supported)
          ListenableBuilder(
            listenable: _transfer,
            builder: (context, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Text(
                    'Downloads include the engine and models from GitHub. Images are processed on this device.'
                        .tl,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                for (final id in modelFamilies.keys) _tool(id),
              ],
            ),
          ),
        ExpansionTile(
          title: Text('Advanced settings'.tl),
          initiallyExpanded:
              selection.models.isNotEmpty ||
              (selection.exe.isNotEmpty && !_isManaged(engine)),
          children: [
            ListTile(
              title: Text('Edit paths for'.tl),
              trailing: Select(
                current: SrEngines.name(engine),
                values: modelFamilies.keys.map(SrEngines.name).toList(),
                onTap: (index) {
                  _advance(modelKey);
                  setState(
                    () => _editing = modelFamilies.keys.elementAt(index),
                  );
                },
              ),
            ),
            pathTile(
              App.isWindows
                  ? 'Trusted executable (.exe)'.tl
                  : 'Trusted executable'.tl,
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
        ),
      ],
    );
    return LayoutBuilder(
      builder: (_, constraints) => constraints.hasBoundedHeight
          ? SingleChildScrollView(child: content)
          : content,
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
                        : (await selectFile(
                            ext: App.isWindows ? const ['exe'] : const [],
                            allowUnknownExtension: !App.isWindows,
                          ))?.path;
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
