import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart' show OrganizationBook;
import 'organization_analyzer.dart';
import 'organization_history.dart';
import 'organization_plan.dart';
import 'organization_session.dart';

part 'organization_dialogs.dart';
part 'organization_preview.dart';
part 'organization_scope.dart';

class RemoteOrganizationPage extends StatefulWidget {
  const RemoteOrganizationPage({
    super.key,
    required this.library,
    this.initialDirectory,
  });

  final RemoteLibrary library;
  final String? initialDirectory;

  @override
  State<RemoteOrganizationPage> createState() => _RemoteOrganizationPageState();
}

String _message(Object error) => switch (error) {
  AiServiceException() => error.message,
  FormatException() => error.message,
  StateError() => error.message,
  RemoteStorageException() => error.message,
  _ => 'Unable to complete the operation. Please try again.'.tl,
};

enum _Filter { all, selected, review, duplicate, missing, conflict, unchanged }

class _RemoteOrganizationPageState extends State<RemoteOrganizationPage> {
  OrganizationMode _mode = OrganizationMode.metadata;
  OrganizationNaming _naming = OrganizationNaming.original;
  bool _groupEditions = true;
  OrganizationAiScope _aiScope = OrganizationAiScope.uncertain;
  late String? _directory = widget.initialDirectory;
  List<AiProfile> _profiles = const [];
  AiProfile? _profile;
  String? _defaultProfileId;
  bool _loadingProfile = true;
  CancelToken? _token;
  OrganizationSession? _session;
  OrganizationAnalyzer? _analyzer;
  List<OrganizationProposal> _proposals = [];
  final _unmovable = <String>{};
  bool _canCreate = false;
  bool _canMove = false;
  bool _previewOnly = false;
  String? _progress;
  String? _error;
  String? _result;
  String? _analysis;
  bool _executing = false;
  _Filter _filter = _Filter.all;
  final _search = TextEditingController();
  int _scanGeneration = 0;

  @override
  void initState() {
    super.initState();
    _loadProfiles();
  }

  @override
  void dispose() {
    _token?.cancel();
    _search.dispose();
    _session?.dispose();
    super.dispose();
  }

  Future<void> _loadProfiles() async {
    try {
      final config = await AiService.instance.settings();
      if (!mounted) return;
      // 临时选择（包括仅本地）优先，原本使用默认服务时才跟随设置变化。
      final selectedId = _profile?.id == _defaultProfileId
          ? config.activeId
          : _profile?.id;
      _defaultProfileId = config.activeId;
      _profiles = config.profiles;
      _profile = _profiles.where((p) => p.id == selectedId).firstOrNull;
    } on AiServiceException catch (error) {
      if (!mounted) return;
      _profiles = const [];
      _defaultProfileId = null;
      _profile = null;
      _error = error.message;
    } finally {
      if (mounted) setState(() => _loadingProfile = false);
    }
  }

  void _clearPlan() {
    _analyzer = null;
    _proposals = [];
    _error = null;
    _result = null;
    _analysis = null;
    _session?.dispose();
    _session = null;
    _filter = _Filter.all;
    _search.clear();
    _unmovable.clear();
  }

  Future<void> _scope() async {
    final choice = await context.to<String>(
      () => _ScopePage(library: widget.library, current: _directory),
    );
    if (!mounted || choice == null) return;
    setState(() => _directory = choice.isEmpty ? null : choice);
  }

  Future<void> _settings() async {
    await context.to<void>(
      () => const Material(child: AiSettingsPage(manageOnly: true)),
    );
    if (!mounted) return;
    setState(() {
      _loadingProfile = true;
      _error = null;
    });
    await _loadProfiles();
  }

  Future<void> _history() async {
    final changed = await context.to<bool>(
      () => OrganizationHistoryPage(library: widget.library),
    );
    if (mounted && changed == true) setState(_clearPlan);
  }

  Future<bool> _discard() async {
    var confirmed = false;
    await showConfirmDialog(
      context: context,
      title: 'Discard the current plan?'.tl,
      content:
          'Your edits and selections will be lost. No files will be changed.'
              .tl,
      confirmText: 'Discard',
      onConfirm: () => confirmed = true,
    );
    return mounted && confirmed;
  }

  void _update(String progress) {
    if (mounted) setState(() => _progress = progress);
  }

  void _cancelScan() {
    final token = _token;
    if (token == null || token.isCancelled) return;
    setState(() => token.cancel());
  }

  Future<OrganizationBatchAction> _batchError(
    int batch,
    int total,
    Object error,
  ) async {
    if (!mounted || _token?.isCancelled == true) {
      return OrganizationBatchAction.stop;
    }
    return await showDialog<OrganizationBatchAction>(
          context: context,
          builder: (context) => ContentDialog(
            title: 'AI batch @batch/@total failed'.tlParams({
              'batch': batch,
              'total': total,
            }),
            content: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                [
                  if (error is AiServiceException) error.message,
                  if (error is FormatException) 'Invalid AI response.'.tl,
                  'Retry this batch, skip it and keep its local results, or discard all AI suggestions and use local rules.'
                      .tl,
                ].join('\n'),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => context.pop(OrganizationBatchAction.stop),
                child: Text('Cancel'.tl),
              ),
              TextButton(
                onPressed: () => context.pop(OrganizationBatchAction.local),
                child: Text('Use local rules'.tl),
              ),
              TextButton(
                onPressed: () => context.pop(OrganizationBatchAction.skip),
                child: Text('Skip this batch'.tl),
              ),
              FilledButton(
                onPressed: () => context.pop(OrganizationBatchAction.retry),
                child: Text('Retry'.tl),
              ),
            ],
          ),
        ) ??
        OrganizationBatchAction.stop;
  }

  Future<void> _scan() async {
    if (_analyzer != null && !await _discard()) return;
    if (!mounted) return;
    final token = CancelToken();
    final roots = _directory == null
        ? widget.library.directories
        : [_directory!];
    setState(() {
      _error = null;
      _progress = 'Scanning folders…'.tl;
      _token = token;
    });
    OrganizationSession? session;
    try {
      session = OrganizationSession(widget.library);
      final entries = await session.scan(
        roots,
        cancelToken: token,
        onProgress: (count) =>
            _update('Scanning folders… @count'.tlParams({'count': count})),
      );
      if (!mounted || token.isCancelled) return;
      final capabilities = await session.capabilities();
      if (!mounted || token.isCancelled) return;
      final analyzer = OrganizationAnalyzer(
        entries,
        roots,
        session.libraryRoots,
      );
      // 库外目录可能混有普通文档、压缩包和照片，缺少分卷依据时由用户确认。
      if (widget.library is OrganizationFolder) {
        for (final work in analyzer.works) {
          if (work.images.isNotEmpty ||
              work.volumes.length == 1 &&
                  (!work.volumes.single.number.numbered ||
                      work.volumes.single.number.unit.isEmpty)) {
            work.review = true;
          }
        }
      }
      final profile = _profile;
      var analysis = 'Local rules'.tl;
      if (profile != null && analyzer.works.isNotEmpty) {
        var scope = _aiScope;
        var names = analyzer.aiNames(scope);
        final noUncertain =
            scope == OrganizationAiScope.uncertain && names.isEmpty;
        if (noUncertain) {
          // 无疑难项时，仍允许用户挑选指定作品，不自动扩大获准发送的范围。
          scope = OrganizationAiScope.all;
          names = analyzer.aiNames(scope);
        }
        if (names.isEmpty) {
          analysis = 'No matching titles to send. Used local rules.'.tl;
        } else {
          final ids = await context.to<Set<String>>(
            () => _AnalysisPage(
              profile: profile,
              names: names,
              directories: {
                for (final work in analyzer.works)
                  if (names.containsKey(work.id)) work.id: work.directory,
              },
              noUncertain: noUncertain,
            ),
          );
          if (!mounted || token.isCancelled || ids == null) return;
          if (ids.isNotEmpty) {
            _update('Analyzing comic titles…'.tl);
            await analyzer.suggest(
              profile,
              token,
              _mode,
              (done, total) => _update(
                'Analyzing comic titles… @done/@total'.tlParams({
                  'done': done,
                  'total': total,
                }),
              ),
              scope: scope,
              selectedIds: ids,
              onBatchError: _batchError,
            );
            if (!mounted || token.isCancelled) return;
            final count = analyzer.works.where((work) => work.suggested).length;
            if (count > 0) {
              analysis = '@service · AI suggestions for @count works'.tlParams({
                'service': profile.name,
                'count': count,
              });
            }
          }
        }
      }
      if (_mode == OrganizationMode.full && _groupEditions) {
        analyzer.groupEditions();
      }
      final proposals = analyzer.compile(_mode, naming: _naming);
      _clearPlan();
      _session = session;
      _scanGeneration++;
      _analyzer = analyzer;
      _analysis = analysis;
      _canCreate = capabilities.create;
      _canMove = capabilities.move;
      _proposals = proposals;
      _checkMoves();
      _previewOnly = !_hasWritable;
      _selectSafe(_proposals);
    } catch (error) {
      if (mounted && !token.isCancelled) _error = _message(error);
    } finally {
      if (session != _session) session?.dispose();
      if (mounted) {
        setState(() {
          _progress = null;
          _token = null;
        });
      }
    }
  }

  Future<void> _preview() async {
    final changes = [for (final plan in _proposals) ...plan.selected];
    if (changes.isEmpty) return;
    final session = _session!;
    setState(() {
      _progress = 'Simulating library scan…'.tl;
      _error = null;
    });
    try {
      final summary = await session.preview(changes);
      if (!mounted) return;
      final writable =
          !_previewOnly &&
          changes.every(
            (change) => change.source == null
                ? _canCreate
                : _canMove && session.canMove(change.source!),
          );
      final confirmed = await context.to<bool>(
        () => _PreviewPage(
          library: widget.library,
          directory: _directory,
          summary: summary,
          writable: writable,
          changes: changes,
          before: session.previewBeforeBooks,
          after: session.previewBooks,
          folders: session.previewDirectories,
        ),
      );
      if (!mounted || confirmed != true || !writable) return;
      setState(() => _executing = true);
      _update('Applying changes…'.tl);
      final result = await session.execute(
        changes,
        onProgress: (done) {
          _update(
            'Applying changes… @done/@total'.tlParams({
              'done': done,
              'total': changes.length,
            }),
          );
        },
      );
      if (mounted) {
        _clearPlan();
        _result = result;
      }
    } catch (error) {
      if (!mounted) return;
      if (_executing && session.needsRescan) _clearPlan();
      _error = _message(error);
    } finally {
      if (mounted) {
        setState(() {
          _progress = null;
          _executing = false;
        });
      }
    }
  }

  void _checkMoves() {
    _unmovable.clear();
    for (final plan in _proposals) {
      if (plan.moves.isNotEmpty &&
          (!_canMove ||
              plan.moves.any((change) => !_session!.canMove(change.source!)))) {
        _unmovable.add(plan.work.id);
      }
    }
  }

  bool get _hasWritable => _proposals.any(
    (plan) =>
        plan.conflicts.isEmpty &&
        (_canCreate && plan.originalMetadata != null ||
            plan.moves.isNotEmpty &&
                plan.moveConflicts.isEmpty &&
                !_unmovable.contains(plan.work.id)),
  );

  bool _allowMove(OrganizationProposal plan) =>
      plan.moves.isNotEmpty &&
      plan.conflicts.isEmpty &&
      plan.moveConflicts.isEmpty &&
      (_previewOnly || !_unmovable.contains(plan.work.id));

  bool _allowCreate(OrganizationProposal plan) =>
      plan.conflicts.isEmpty &&
      (_canCreate || _previewOnly) &&
      plan.selectedMetadata != null;

  void _select(OrganizationProposal plan, bool selected) {
    plan.work.move = selected && _allowMove(plan);
    plan.work.create = selected && _allowCreate(plan);
  }

  void _selectSafe(Iterable<OrganizationProposal> plans) {
    for (final plan in plans) {
      if (plan.duplicate ||
          plan.work.review ||
          plan.conflicts.isNotEmpty ||
          plan.moveConflicts.isNotEmpty ||
          plan.missingNumbers.isNotEmpty) {
        continue;
      }
      _select(plan, true);
    }
  }

  void _recompile() {
    // 已人工勾选的疑似重复项，不能因为编辑另一部作品而被取消。
    final duplicates = {
      for (final plan in _proposals)
        if (plan.duplicate) plan.work.id,
    };
    _proposals = _analyzer!.compile(_mode, naming: _naming);
    _checkMoves();
    if (!_hasWritable) _previewOnly = true;
    for (final plan in _proposals) {
      if (plan.duplicate && !duplicates.contains(plan.work.id) ||
          plan.work.move && !_allowMove(plan)) {
        plan.work.move = plan.work.create = false;
      } else if (!_allowCreate(plan)) {
        plan.work.create = false;
      }
    }
    _error = null;
  }

  Future<void> _edit(
    OrganizationWork work, [
    OrganizationVolume? volume,
  ]) async {
    final result = await showDialog<({String title, String author})>(
      context: context,
      builder: (context) =>
          _WorkEditorDialog(work: work, volume: volume, proposals: _proposals),
    );
    if (!mounted || result == null) return;
    if (result.title == work.title && result.author == work.author) return;
    setState(() {
      if (volume != null) {
        _analyzer!.reassign(work, volume, result.title);
      } else {
        work.title = result.title;
        work.author = result.author;
        work.move = false;
        work.create = false;
        work.suggested = false;
      }
      _recompile();
    });
  }

  Future<void> _serial(OrganizationWork work, OrganizationVolume volume) async {
    final value = await showDialog<String>(
      context: context,
      builder: (context) => _VolumeNumberDialog(volume),
    );
    if (!mounted || value == null) return;
    setState(() {
      if (_analyzer!.setSerial(work, volume, value)) _recompile();
    });
  }

  String get _modeName => switch (_mode) {
    OrganizationMode.metadata => 'Add missing metadata only'.tl,
    OrganizationMode.rename => 'Standardize file names'.tl,
    OrganizationMode.full => 'Organize into work folders'.tl,
  };

  Widget _option<T extends Object>(
    String label,
    T value,
    Map<T, String> options,
    ValueChanged<T> onChanged, {
    Key? key,
  }) {
    if (context.modernTheme != null) {
      final keys = options.keys.toList();
      return Select(
        key: key,
        title: Text(label),
        current: options[value],
        selectedIndex: keys.indexOf(value),
        values: options.values.toList(),
        onTap: (index) => onChanged(keys[index]),
      );
    }
    return DropdownButtonFormField<T>(
      key: key,
      initialValue: value,
      isExpanded: true,
      isDense: false,
      itemHeight: null,
      decoration: InputDecoration(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        labelText: label,
        border: const OutlineInputBorder(),
      ),
      items: [
        for (final entry in options.entries)
          DropdownMenuItem(
            value: entry.key,
            child: Text(
              entry.value,
              overflow: value is String ? TextOverflow.ellipsis : null,
            ),
          ),
      ],
      onChanged: (next) => onChanged(next!),
    );
  }

  Widget _settingsPanel() {
    final profile = _profile;
    final modern = context.modernTheme != null;
    final text = Theme.of(context).textTheme;
    final hintStyle = text.bodySmall?.copyWith(
      color: modern ? context.colorScheme.onSurfaceVariant : null,
    );
    Widget hint(String message) => Padding(
      padding: modern
          ? const EdgeInsets.fromLTRB(16, 0, 16, 12)
          : const EdgeInsets.only(top: 8),
      child: Text(message, style: hintStyle),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_result != null)
          ModernPanel(
            child: ListTile(
              leading: const Icon(Icons.task_alt),
              title: SelectableText(_result!),
              subtitle: Text('Organization history'.tl),
              trailing: const Icon(Icons.arrow_right),
              onTap: _history,
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            'Scan a folder, review suggestions and simulate the result. Files change only after final confirmation.'
                .tl,
            style: text.bodyMedium,
          ),
        ),
        ModernPanel(
          child: SettingsRows(
            children: [
              ListTile(
                leading: Icon(
                  Icons.folder_open,
                  color: modern ? context.colorScheme.primary : null,
                ),
                title: Text(widget.library.name),
                subtitle: Text(
                  _directory ??
                      [
                        if (widget.library is! OrganizationFolder)
                          'Entire library'.tl,
                        ...widget.library.directories,
                      ].join('\n'),
                ),
                trailing: const Icon(Icons.arrow_right),
                onTap: _scope,
              ),
              Padding(
                padding: modern
                    ? EdgeInsets.zero
                    : const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _option(
                      'Organization mode'.tl,
                      _mode,
                      {
                        OrganizationMode.metadata:
                            'Add missing metadata only'.tl,
                        OrganizationMode.rename: 'Standardize file names'.tl,
                        OrganizationMode.full: 'Organize into work folders'.tl,
                      },
                      (value) => setState(() => _mode = value),
                    ),
                    hint(switch (_mode) {
                      OrganizationMode.metadata =>
                        'Create missing metadata.json files. Keep all existing names and folders.'
                            .tl,
                      OrganizationMode.rename =>
                        'Rename comics and matching attachments in place. Adding missing metadata is optional.'
                            .tl,
                      OrganizationMode.full =>
                        'Group volumes into work folders, for example Night/Night 01.cbz. Matching attachments move with them.'
                            .tl,
                    }),
                    if (_mode != OrganizationMode.metadata) ...[
                      if (!modern) const SizedBox(height: 16),
                      _option(
                        'Volume naming'.tl,
                        _naming,
                        {
                          OrganizationNaming.original:
                              'Keep volume labels · Night Vol.1.cbz'.tl,
                          OrganizationNaming.volume:
                              'Volume label · Night @label.cbz'.tlParams({
                                'label': '第01卷',
                              }),
                          OrganizationNaming.number:
                              'Number only · Night 01.cbz'.tl,
                        },
                        (value) => setState(() => _naming = value),
                      ),
                      if (_mode == OrganizationMode.full)
                        SwitchListTile(
                          contentPadding: modern ? null : EdgeInsets.zero,
                          title: Text('Group editions in one work folder'.tl),
                          subtitle: Text(
                            'Use explicit edition labels to suggest subfolders. Review each group before selecting it.'
                                .tl,
                          ),
                          value: _groupEditions,
                          onChanged: (value) =>
                              setState(() => _groupEditions = value),
                        ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
        if (!modern) const Divider(height: 28),
        ModernPanel(
          child: SettingsRows(
            children: [
              ListTile(
                leading: Icon(
                  Icons.auto_awesome_outlined,
                  color: modern ? context.colorScheme.primary : null,
                ),
                title: Text('AI services'.tl),
                subtitle: Text(
                  _profiles.isEmpty
                      ? 'You can preview local rules or configure an AI service.'
                            .tl
                      : 'Manage services and the default selection.'.tl,
                ),
                trailing: const Icon(Icons.arrow_right),
                onTap: _loadingProfile ? null : _settings,
              ),
              if (_loadingProfile)
                const LinearProgressIndicator()
              else if (_profiles.isNotEmpty)
                Padding(
                  padding: modern
                      ? EdgeInsets.zero
                      : const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _option(
                        'Use for this scan'.tl,
                        profile?.id ?? '',
                        {
                          '': 'Local rules'.tl,
                          for (final item in _profiles) item.id: item.name,
                        },
                        (id) => setState(() {
                          _profile = _profiles
                              .where((p) => p.id == id)
                              .firstOrNull;
                        }),
                        key: ValueKey(profile?.id),
                      ),
                      if (profile != null) ...[
                        Padding(
                          padding: modern
                              ? const EdgeInsets.symmetric(horizontal: 16)
                              : const EdgeInsets.only(top: 8),
                          child: Text(
                            '${profile.baseUrl.host} · ${profile.model}',
                            style: modern ? hintStyle : null,
                          ),
                        ),
                        if (!modern) const SizedBox(height: 12),
                        _option(
                          'Titles to analyze'.tl,
                          _aiScope,
                          {
                            OrganizationAiScope.uncertain:
                                'Uncertain titles only'.tl,
                            OrganizationAiScope.all: 'All eligible titles'.tl,
                          },
                          (value) => setState(() => _aiScope = value),
                        ),
                        hint(
                          'Review and select the names to send after scanning. AI requests may incur charges.'
                              .tl,
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Future<void> _showFiles(
    List<RemoteEntry> files, [
    OrganizationProposal? plan,
  ]) async {
    final work = plan?.work;
    final selected =
        await showDialog<({OrganizationVolume volume, bool serial})>(
          context: context,
          builder: (context) =>
              _OrganizationFilesDialog(files: files, mode: _mode, plan: plan),
        );
    if (!mounted || selected == null || work == null) return;
    if (selected.serial) {
      await _serial(work, selected.volume);
    } else {
      await _edit(work, selected.volume);
    }
  }

  Widget _workTile(OrganizationProposal plan) {
    final work = plan.work;
    final editions = {
      for (final volume in work.volumes)
        if (volume.edition.isNotEmpty) volume.edition,
    };
    final blocked = plan.conflicts.isNotEmpty;
    final metadata = plan.selectedMetadata;
    final selected = work.move || work.create;
    final canSelect = _allowMove(plan) || _allowCreate(plan);
    final conflicts = {...plan.conflicts, ...plan.moveConflicts};
    final warnings = [
      if (work.volumes.length > 1)
        '@count volumes'.tlParams({'count': work.volumes.length}),
      ...editions,
      if (conflicts.isNotEmpty) 'Conflict'.tl,
      if (plan.duplicate) 'Possible duplicate'.tl,
      if (plan.missingNumbers.isNotEmpty) 'Missing volumes'.tl,
      if (work.review) 'Needs review'.tl,
      if (work.suggested) 'AI suggestion'.tl,
      if (work.author.isNotEmpty) work.author,
      if (_matches(plan, _Filter.unchanged)) 'No changes'.tl,
    ];
    return ExpansionTile(
      key: PageStorageKey(work.id),
      shape: context.modernTheme == null ? null : const Border(),
      leading: canSelect
          ? Checkbox(
              value: selected,
              onChanged: (value) => setState(() => _select(plan, value!)),
            )
          : Icon(
              conflicts.isNotEmpty
                  ? Icons.warning_amber
                  : work.images.isEmpty
                  ? Icons.menu_book
                  : Icons.collections_outlined,
              color: conflicts.isNotEmpty ? context.colorScheme.error : null,
            ),
      title: Text(work.title),
      subtitle: Text(
        [
          if (warnings.isNotEmpty) warnings.join(' · '),
          work.directory,
        ].join('\n'),
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          children: [
            TextButton.icon(
              onPressed: () => _edit(work),
              icon: const Icon(Icons.edit_outlined),
              label: Text('Edit comic details'.tl),
            ),
            TextButton.icon(
              onPressed: () => _showFiles(work.files.toList(), plan),
              icon: const Icon(Icons.folder_open),
              label: Text(
                _mode != OrganizationMode.metadata && work.volumes.isNotEmpty
                    ? 'View files and edit volumes'.tl
                    : 'View all files'.tl,
              ),
            ),
          ],
        ),
        if (plan.duplicateNumbers.isNotEmpty)
          SelectableText(
            'Duplicate volumes: @numbers'.tlParams({
              'numbers': plan.duplicateNumbers.join(', '),
            }),
          ),
        if (plan.missingNumbers.isNotEmpty)
          SelectableText(
            'Missing volumes: @numbers'.tlParams({
              'numbers': plan.missingNumbers.join(', '),
            }),
          ),
        if (conflicts.isNotEmpty) ...[
          Text(
            blocked || metadata == null
                ? 'Conflicting or unsafe paths will be skipped.'.tl
                : 'Moves are blocked. You can still add missing metadata at the original location.'
                      .tl,
            style: TextStyle(color: context.colorScheme.error),
          ),
          SelectableText(conflicts.join('\n')),
        ],
        if (plan.moves.isNotEmpty) ...[
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: work.move,
            title: Text(
              'Move or rename @count files'.tlParams({
                'count': plan.moves.length,
              }),
            ),
            subtitle: _unmovable.contains(work.id)
                ? Text('Preview only'.tl)
                : null,
            onChanged: !_allowMove(plan)
                ? null
                : (value) => setState(() {
                    work.move = value!;
                    if (!_allowCreate(plan) ||
                        plan.selectedMetadata?.destination !=
                            metadata?.destination) {
                      work.create = false;
                    }
                  }),
          ),
          for (final change in plan.moves.take(3))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: SelectableText(
                '${change.source!.path}\n→ ${change.destination}',
              ),
            ),
          if (plan.moves.length > 3)
            TextButton(
              onPressed: () => _showFiles(work.files.toList(), plan),
              child: Text('View all files'.tl),
            ),
        ],
        if (metadata != null) ...[
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: work.create,
            title: Text('Create metadata'.tl),
            subtitle: Text(
              [
                metadata.destination,
                if (!_canCreate) 'Preview only'.tl,
              ].join('\n'),
            ),
            onChanged: !_allowCreate(plan)
                ? null
                : (value) => setState(() => work.create = value!),
          ),
          _MetadataPreview(metadata),
        ],
      ],
    );
  }

  bool _matches(OrganizationProposal item, _Filter filter) => switch (filter) {
    _Filter.all => true,
    _Filter.selected => item.work.move || item.work.create,
    _Filter.review => item.work.review,
    _Filter.duplicate => item.duplicate,
    _Filter.missing => item.missingNumbers.isNotEmpty,
    _Filter.conflict =>
      item.conflicts.isNotEmpty || item.moveConflicts.isNotEmpty,
    _Filter.unchanged =>
      item.moves.isEmpty &&
          item.originalMetadata == null &&
          item.conflicts.isEmpty &&
          item.moveConflicts.isEmpty,
  };

  Widget _summary(
    List<OrganizationProposal> matches,
    List<OrganizationProposal> visible,
  ) {
    final retained = _analyzer!.retained;
    final labels = {
      _Filter.all: 'All'.tl,
      _Filter.selected: 'Selected'.tl,
      _Filter.review: 'Needs review'.tl,
      _Filter.duplicate: 'Possible duplicate'.tl,
      _Filter.missing: 'Missing volumes'.tl,
      _Filter.conflict: 'Conflict'.tl,
      _Filter.unchanged: 'No changes'.tl,
    };
    final counts = {
      for (final filter in labels.keys)
        filter: matches.where((item) => _matches(item, filter)).length,
    };
    final unsupported =
        _unmovable.isNotEmpty ||
        !_canCreate &&
            _proposals.any(
              (p) => p.originalMetadata != null || p.metadata != null,
            );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '@count works'.tlParams({'count': matches.length}),
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: 4),
          Text(
            [
              widget.library.name,
              _directory ?? widget.library.directories.join(', '),
              _modeName,
              _analysis!,
            ].join(' · '),
          ),
          Wrap(
            children: [
              TextButton.icon(
                onPressed: () async {
                  if (await _discard() && mounted) setState(_clearPlan);
                },
                icon: const Icon(Icons.tune),
                label: Text('Change settings'.tl),
              ),
              TextButton.icon(
                onPressed: _scan,
                icon: const Icon(Icons.refresh),
                label: Text('Rescan'.tl),
              ),
            ],
          ),
          if (retained.isNotEmpty)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.help_outline),
              title: Text(
                '@count unassigned files will stay in place'.tlParams({
                  'count': retained.length,
                }),
              ),
              trailing: const Icon(Icons.arrow_right),
              onTap: () => _showFiles(retained),
            ),
          if (unsupported || _previewOnly && _hasWritable)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('Preview only'.tl),
              subtitle: Text(
                'Unsupported changes are available for preview only.'.tl,
              ),
              value: _previewOnly,
              onChanged: !_hasWritable
                  ? null
                  : (value) => setState(() {
                      _previewOnly = value;
                      if (!value) {
                        for (final plan in _proposals) {
                          if (!_allowMove(plan) && plan.work.move) {
                            plan.work.move = plan.work.create = false;
                          }
                          if (!_allowCreate(plan)) plan.work.create = false;
                        }
                      }
                    }),
            ),
          if (_proposals.isNotEmpty) ...[
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Search title, author or path'.tl,
                border: context.modernTheme == null
                    ? const OutlineInputBorder()
                    : null,
                isDense: true,
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear'.tl,
                        onPressed: () => setState(_search.clear),
                        icon: const Icon(Icons.clear),
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: [
                for (final entry in labels.entries)
                  if (entry.key == _Filter.all ||
                      entry.key == _Filter.selected ||
                      entry.key == _filter ||
                      counts[entry.key]! > 0)
                    ChoiceChip(
                      label: Text('${entry.value} (${counts[entry.key]})'),
                      selected: _filter == entry.key,
                      onSelected: (selected) => setState(() {
                        _filter = selected ? entry.key : _Filter.all;
                      }),
                    ),
              ],
            ),
            Wrap(
              children: [
                TextButton(
                  onPressed: visible.isEmpty
                      ? null
                      : () => setState(() => _selectSafe(visible)),
                  child: Text('Select safe matches'.tl),
                ),
                TextButton(
                  onPressed: visible.isEmpty
                      ? null
                      : () => setState(() {
                          for (final item in visible) {
                            _select(item, false);
                          }
                        }),
                  child: Text('Deselect matches'.tl),
                ),
                if (visible.length != _proposals.length)
                  TextButton(
                    onPressed: () => setState(() {
                      for (final item in _proposals) {
                        _select(item, false);
                      }
                    }),
                    child: Text('Deselect all'.tl),
                  ),
              ],
            ),
            if (visible.isEmpty) Text('No matching works.'.tl),
          ] else
            Text('No comics found in this folder.'.tl),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final reviewing = _analyzer != null;
    final query = _search.text.trim().toLowerCase();
    final canceling = _token?.isCancelled == true;
    final matches = query.isEmpty
        ? _proposals
        : _proposals.where((plan) {
            final work = plan.work;
            return work.title.toLowerCase().contains(query) ||
                work.author.toLowerCase().contains(query) ||
                work.files.any(
                  (file) => file.path.toLowerCase().contains(query),
                ) ||
                plan.moves.any(
                  (move) => move.destination.toLowerCase().contains(query),
                ) ||
                plan.originalMetadata?.destination.toLowerCase().contains(
                      query,
                    ) ==
                    true ||
                plan.metadata?.destination.toLowerCase().contains(query) ==
                    true;
          }).toList();
    final visible = _filter == _Filter.all
        ? matches
        : matches.where((plan) => _matches(plan, _filter)).toList();
    var count = 0;
    var selected = 0;
    for (final plan in _proposals) {
      if (_matches(plan, _Filter.selected)) selected++;
      if (plan.work.move) count += plan.moves.length;
      if (plan.work.create && plan.selectedMetadata != null) count++;
    }
    final hidden = visible.length == _proposals.length
        ? 0
        : selected - visible.where((p) => _matches(p, _Filter.selected)).length;
    return PopScope(
      canPop: !_executing && !reviewing && _token == null,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || _executing) return;
        if (_token != null) {
          _cancelScan();
          return;
        }
        if (reviewing && progress == null && await _discard() && mounted) {
          context.pop();
        }
      },
      child: Scaffold(
        appBar: Appbar(
          title: Text('AI organization'.tl),
          actions: selectionBarActions(context, [
            IconButton(
              tooltip: 'Organization history'.tl,
              onPressed: progress == null ? _history : null,
              icon: const Icon(Icons.history),
            ),
          ]),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: progress != null
                  ? SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(),
                          const SizedBox(height: 16),
                          Text(
                            canceling
                                ? 'Canceling… Waiting for the current request to finish.'
                                      .tl
                                : progress,
                          ),
                          if (_token != null && !canceling)
                            TextButton(
                              onPressed: _cancelScan,
                              child: Text('Cancel'.tl),
                            ),
                        ],
                      ),
                    )
                  : LayoutBuilder(
                      builder: (context, size) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: SmoothCustomScrollView(
                              key: reviewing
                                  ? PageStorageKey(_scanGeneration)
                                  : null,
                              slivers: [
                                SliverToBoxAdapter(
                                  child: reviewing
                                      ? ModernPanel(
                                          child: _summary(matches, visible),
                                        )
                                      : _settingsPanel(),
                                ),
                                SliverList.builder(
                                  itemCount: visible.length,
                                  itemBuilder: (context, index) => ModernPanel(
                                    child: _workTile(visible[index]),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight: size.maxHeight / 2,
                            ),
                            child: SingleChildScrollView(
                              primary: false,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (_error != null)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        16,
                                        8,
                                        16,
                                        0,
                                      ),
                                      child: SelectableText(
                                        _error!,
                                        style: TextStyle(
                                          color: context.colorScheme.error,
                                        ),
                                      ),
                                    ),
                                  if (hidden > 0)
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        16,
                                        8,
                                        16,
                                        0,
                                      ),
                                      child: Text(
                                        '@count selected works are hidden and included in the preview.'
                                            .tlParams({'count': hidden}),
                                        style: Theme.of(
                                          context,
                                        ).textTheme.bodySmall,
                                      ),
                                    ),
                                  if (!reviewing || _proposals.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.all(12),
                                      child: FilledButton.icon(
                                        style: context.modernTheme == null
                                            ? actionButtonStyle
                                            : null,
                                        onPressed: reviewing
                                            ? count == 0
                                                  ? null
                                                  : _preview
                                            : _loadingProfile
                                            ? null
                                            : _scan,
                                        icon: Icon(
                                          reviewing
                                              ? Icons.preview_outlined
                                              : Icons.manage_search,
                                        ),
                                        label: Text(
                                          reviewing
                                              ? 'Preview @count changes'
                                                    .tlParams({'count': count})
                                              : _result == null
                                              ? 'Scan folders'.tl
                                              : 'Rescan'.tl,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
