import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart'
    show BangumiService, BangumiSettingsPage;
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart' show OrganizationBook;
import 'organization_analyzer.dart';
import 'organization_history.dart';
import 'organization_metadata.dart';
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

enum _Filter {
  all,
  selected,
  ai,
  bangumi,
  review,
  duplicate,
  missing,
  conflict,
  unchanged,
}

class _LayoutSummary extends StatelessWidget {
  const _LayoutSummary({required this.plan});

  final OrganizationProposal plan;

  @override
  Widget build(BuildContext context) {
    final destinations = {
      for (final move in plan.moves) move.source!.path: move.destination,
    };
    final categories = <String, List<String>>{};
    for (final v in plan.work.volumes) {
      final target = destinations[v.file.path] ?? v.file.path;
      (categories[v.edition] ??= []).add(target.split('/').last);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          plan.destinationDirectory ?? plan.work.directory,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        for (final entry in categories.entries)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 12, top: 6),
            child: Text(
              '${entry.key}/ · ${'@count files'.tlParams({'count': entry.value.length})}\n'
              '${entry.value.first}${entry.value.length > 1 ? ' … ${entry.value.last}' : ''}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
      ],
    );
  }
}

class _RemoteOrganizationPageState extends State<RemoteOrganizationPage> {
  bool _renameFiles = true;
  bool _groupByTitle = true;
  bool _groupEditions = true;
  bool _smartLayout = true;
  bool _createMetadata = BangumiService().isConnected;
  bool _matchBangumi = BangumiService().isConnected;
  ExistingMetadataPolicy _existingMetadata = ExistingMetadataPolicy.basicOnly;
  bool _chooseNames = false;
  bool _chooseLookups = false;
  int _failedBatches = 0;
  String? _batchFailure;
  OrganizationNaming _naming = OrganizationNaming.volume;
  OrganizationAiScope _aiScope = OrganizationAiScope.uncertain;
  late String? _directory = widget.initialDirectory;
  List<AiProfile> _profiles = const [];
  AiProfile? _defaultProfile;
  AiProfile? _temporaryProfile;
  bool _localOnly = false;
  bool _loadingProfile = true;
  CancelToken? _token;
  OrganizationSession? _session;
  OrganizationMetadataLookup? _lookup;
  OrganizationAnalyzer? _analyzer;
  List<OrganizationProposal> _proposals = [];
  final _unmovable = <String>{};
  bool _canCreate = false;
  bool _canMove = false;
  bool _previewOnly = false;
  String? _progress;
  String? _error;
  String? _result;
  int _fileCount = 0;
  String? _analysis;
  bool _executing = false;
  _Filter _filter = _Filter.all;
  final _search = TextEditingController();
  int _scanGeneration = 0;

  AiProfile? get _profile =>
      _localOnly ? null : _temporaryProfile ?? _defaultProfile;

  bool get _useLayout =>
      _smartLayout && _profile != null && _groupByTitle && _renameFiles;
  bool get _useBangumi => _createMetadata && _matchBangumi;
  bool get _hasActions => _renameFiles || _groupByTitle || _createMetadata;
  OrganizationMode get _mode => _groupByTitle
      ? OrganizationMode.full
      : _renameFiles
      ? OrganizationMode.rename
      : OrganizationMode.metadata;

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
      _profiles = config.profiles;
      _defaultProfile = config.active;
      // 临时选择与默认服务分开。服务已被删除时，不擅自改用其他模型。
      if (_temporaryProfile case final chosen?) {
        _temporaryProfile = _profiles
            .where((p) => p.id == chosen.id)
            .firstOrNull;
        if (_temporaryProfile == null) _localOnly = true;
      }
    } on AiServiceException catch (error) {
      if (!mounted) return;
      _profiles = const [];
      _defaultProfile = null;
      _temporaryProfile = null;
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
    _lookup = null;
    _filter = _Filter.all;
    _search.clear();
    _unmovable.clear();
  }

  Future<void> _scope() async {
    final choice = await context.to<String>(
      () => _ScopePage(library: widget.library, current: _directory),
    );
    if (!mounted || choice == null) return;
    final directory = choice.isEmpty ? null : choice;
    if (directory == _directory) return;
    setState(() {
      _directory = directory;
      _result = null;
      _error = null;
    });
  }

  Future<void> _settings({bool addService = false}) async {
    if (addService) {
      if (await showAiServiceEditor(context) != true) return;
    } else {
      await context.to<void>(
        () => const Material(child: AiSettingsPage(manageOnly: true)),
      );
    }
    if (!mounted) return;
    setState(() {
      _loadingProfile = true;
      _error = null;
    });
    await _loadProfiles();
  }

  Future<void> _toggleAi(bool enabled, {bool choose = false}) async {
    if (!enabled) {
      setState(() => _localOnly = true);
      return;
    }
    if (_profiles.isEmpty) {
      await _settings(addService: true);
      return;
    }
    // 主入口明确选用本次服务。高级开关可恢复已选服务，但不替用户从多个服务中挑选。
    if (choose ||
        _profiles.length > 1 &&
            _temporaryProfile == null &&
            _defaultProfile == null) {
      final selected = await showDialog<AiProfile>(
        context: context,
        builder: (context) => ContentDialog(
          title: 'Use for this scan'.tl,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in _profiles)
                ListTile(
                  title: Text(item.name),
                  subtitle: Text('${item.model} · ${item.baseUrl.host}'),
                  onTap: () => context.pop(item),
                ),
            ],
          ),
        ),
      );
      if (!mounted || selected == null) return;
      _temporaryProfile = selected;
    }
    setState(() {
      _localOnly = false;
      if (_defaultProfile == null) _temporaryProfile ??= _profiles.singleOrNull;
    });
  }

  Future<void> _toggleBangumi(bool enabled) async {
    if (enabled && !BangumiService().isConnected) {
      await showPopUpWidget<void>(context, const BangumiSettingsPage());
      if (!mounted || !BangumiService().isConnected) return;
    }
    setState(() {
      _matchBangumi = enabled;
      if (enabled) _createMetadata = true;
    });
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
    if (!_chooseNames) {
      _failedBatches++;
      _batchFailure ??= error is AiServiceException
          ? error.message
          : 'Invalid AI response. Check the service and model.'.tl;
      return OrganizationBatchAction.skip;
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

  List<OrganizationProposal> _compile(OrganizationAnalyzer analyzer) =>
      analyzer.compile(
        _mode,
        naming: _useLayout ? OrganizationNaming.volume : _naming,
        renameFiles: _renameFiles,
        createMetadata: _createMetadata,
      );

  Future<bool> _queryMetadata(
    OrganizationMetadataLookup lookup,
    List<OrganizationProposal> plans,
    CancelToken token, {
    bool retry = false,
  }) async {
    final works = retry ? [plans.single.work] : lookup.candidates(plans);
    if (works.isEmpty) return true;
    final ids = _chooseLookups && !retry
        ? await showDialog<Set<String>>(
            context: context,
            builder: (_) => _BangumiLookupDialog(works: works),
          )
        : {for (final work in works) work.id};
    if (ids == null || !mounted || token.isCancelled) return false;
    if (ids.isEmpty) return true;
    await lookup.match(plans, ids, token, (done, total) {
      _update(
        'Matching Bangumi metadata… @done/@total'.tlParams({
          'done': done,
          'total': total,
        }),
      );
    });
    return mounted && !token.isCancelled;
  }

  Future<void> _retryMetadata(OrganizationProposal plan) async {
    final token = CancelToken();
    setState(() {
      _error = null;
      _token = token;
      _progress = 'Match with Bangumi'.tl;
    });
    try {
      if (!await _queryMetadata(_lookup!, [plan], token, retry: true) ||
          !mounted) {
        return;
      }
      _recompile();
    } finally {
      if (mounted) {
        setState(() {
          _token = null;
          _progress = null;
        });
      }
    }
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
      _failedBatches = 0;
      _batchFailure = null;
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
      var usedLayout = false;
      if (profile != null && analyzer.works.isNotEmpty) {
        final layout =
            _useLayout && analyzer.works.any((work) => work.volumes.isNotEmpty);
        var scope = layout ? OrganizationAiScope.all : _aiScope;
        var names = layout
            ? analyzer.layoutNames(scope)
            : analyzer.aiNames(scope);
        final noUncertain =
            scope == OrganizationAiScope.uncertain && names.isEmpty;
        if (noUncertain && _chooseNames) {
          // 无疑难项时，仍允许用户挑选指定作品，不自动扩大获准发送的范围。
          scope = OrganizationAiScope.all;
          names = analyzer.aiNames(scope);
        }
        if (names.isEmpty) {
          analysis = 'No matching titles to send. Used local rules.'.tl;
        } else {
          final ids = _chooseNames
              ? await context.to<Set<String>>(
                  () => _AnalysisPage(
                    profile: profile,
                    names: names,
                    smartLayout: layout,
                    directories: layout
                        ? analyzer.layoutDirectories
                        : {
                            for (final work in analyzer.works)
                              if (names.containsKey(work.id))
                                work.id: work.directory,
                          },
                    noUncertain: noUncertain,
                  ),
                )
              : names.keys.toSet();
          if (!mounted || token.isCancelled || ids == null) return;
          if (ids.isNotEmpty) {
            _update('Analyzing comic titles…'.tl);
            void report(int done, int total) => _update(
              'Analyzing comic titles… @done/@total'.tlParams({
                'done': done,
                'total': total,
              }),
            );
            if (layout) {
              usedLayout = await analyzer.suggestLayout(
                profile,
                token,
                report,
                scope: scope,
                selectedIds: ids,
                groupEditions: _groupEditions,
                onBatchError: _batchError,
              );
            } else {
              await analyzer.suggest(
                profile,
                token,
                _mode,
                report,
                scope: scope,
                selectedIds: ids,
                renameFiles: _renameFiles,
                onBatchError: _batchError,
              );
            }
            if (!mounted || token.isCancelled) return;
            analysis = analyzer.works.any((work) => work.analyzedByAi)
                ? '${profile.name} · ${profile.model}'
                : 'No AI suggestions applied. Used local rules.'.tl;
          }
        }
      }
      if (!usedLayout && _mode == OrganizationMode.full && _groupEditions) {
        analyzer.groupEditions();
      }
      var proposals = _compile(analyzer);
      OrganizationMetadataLookup? lookup;
      if (_useBangumi && proposals.isNotEmpty) {
        lookup = OrganizationMetadataLookup(
          session,
          entries,
          existing: _existingMetadata,
        );
        final eligible = <OrganizationProposal>[];
        for (final plan in proposals) {
          if (usedLayout &&
                  plan.work.volumes.isNotEmpty &&
                  !plan.work.smartLayout ||
              plan.work.review && !_chooseLookups ||
              plan.duplicate ||
              plan.conflicts.isNotEmpty ||
              plan.moveConflicts.isNotEmpty) {
            plan.work.requireMatchedMetadata = true;
            plan.work.metadataStatus = OrganizationMetadataStatus.pending;
          } else {
            eligible.add(plan);
          }
        }
        if (!await _queryMetadata(lookup, eligible, token) || !mounted) return;
        proposals = _compile(analyzer);
      }
      _clearPlan();
      _session = session;
      session = null;
      _lookup = lookup;
      _scanGeneration++;
      _analyzer = analyzer;
      _fileCount = entries.where((entry) => !entry.isDirectory).length;
      _analysis = analysis;
      _canCreate = capabilities.create;
      _canMove = capabilities.move;
      _proposals = proposals;
      _checkMoves();
      _previewOnly = !_hasWritable;
      _selectSafe(_proposals);
      // 正常流程直接模拟并展示将写入的清单。只有需要调整时才进入详细方案。
      _token = null;
      _progress = null;
      await _preview();
    } catch (error) {
      if (mounted && !token.isCancelled) _error = _message(error);
    } finally {
      session?.dispose();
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
      final summary = await session.preview(
        changes,
        expectedWorks: [for (final plan in _proposals) ?plan.expectedWork],
      );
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
          report: _report,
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
        _temporaryProfile = null;
        _aiScope = OrganizationAiScope.uncertain;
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

  String get _report {
    final works = _proposals.map((plan) => plan.work);
    final ai = works.where((work) => work.smartLayout && work.move).length;
    final matched = works
        .where((work) => work.create && work.metadata != null)
        .length;
    final skipped = works
        .where(
          (work) => work.metadataStatus == OrganizationMetadataStatus.noMatch,
        )
        .length;
    final failed = works
        .where(
          (work) => work.metadataStatus == OrganizationMetadataStatus.failed,
        )
        .length;
    final unselected = _proposals
        .where(
          (plan) =>
              !_matches(plan, _Filter.selected) &&
              !_matches(plan, _Filter.unchanged),
        )
        .length;
    return [
      if (ai > 0) 'AI organized @count works'.tlParams({'count': ai}),
      if (matched > 0)
        'Bangumi metadata for @count works'.tlParams({'count': matched}),
      if (skipped > 0)
        'No metadata match for @count works'.tlParams({'count': skipped}),
      if (failed > 0)
        '${'Bangumi lookup failed'.tl} · ${'@count works'.tlParams({'count': failed})}',
      if (_failedBatches > 0)
        '@count AI batches skipped'.tlParams({'count': _failedBatches}),
      ?_batchFailure,
      if (unselected > 0)
        '@count works excluded. Open Adjust plan to review.'.tlParams({
          'count': unselected,
        }),
    ].join(' · ');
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
        (_canWriteMetadata(plan) && plan.originalMetadata != null ||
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
      (_canWriteMetadata(plan) || _previewOnly) &&
      plan.selectedMetadata != null;

  bool _canWriteMetadata(OrganizationProposal plan) =>
      _canCreate &&
      (plan.work.metadataSource == null ||
          _canMove && _session!.canMove(plan.work.metadataSource!));

  void _select(OrganizationProposal plan, bool selected) {
    plan.work.move = selected && _allowMove(plan);
    plan.work.create = selected && _allowCreate(plan);
  }

  // 已手动取消其中一类操作时，批选不能重新勾上它。
  bool _canSelectSafely(OrganizationProposal plan) =>
      !plan.work.move &&
      !plan.work.create &&
      !plan.duplicate &&
      !plan.work.review &&
      plan.conflicts.isEmpty &&
      plan.moveConflicts.isEmpty &&
      plan.missingNumbers.isEmpty &&
      (_allowMove(plan) || _allowCreate(plan));

  void _selectSafe(Iterable<OrganizationProposal> plans) {
    for (final plan in plans.where(_canSelectSafely)) {
      _select(plan, true);
    }
  }

  void _recompile() {
    // 首次没有匹配结果时可能没有任何可写项。重试成功后，只保留用户主动选的仅预览模式。
    final keepPreviewOnly = _previewOnly && _hasWritable;
    // 已人工勾选的疑似重复项，不能因为编辑另一部作品而被取消。
    final duplicates = {
      for (final plan in _proposals)
        if (plan.duplicate) plan.work.id,
    };
    _proposals = _compile(_analyzer!);
    _checkMoves();
    _previewOnly = keepPreviewOnly || !_hasWritable;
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
    OrganizationProposal plan, [
    OrganizationVolume? volume,
  ]) async {
    final work = plan.work;
    final result = await showDialog<({String title, String author})>(
      context: context,
      builder: (context) => _WorkEditorDialog(
        work: work,
        volume: volume,
        proposals: _proposals,
        canEditAuthor:
            _useBangumi ||
            plan.originalMetadata != null ||
            plan.metadata != null,
      ),
    );
    if (!mounted || result == null) return;
    if (result.title == work.title && result.author == work.author) return;
    setState(() {
      if (volume != null) {
        _analyzer!.reassign(work, volume, result.title);
        if (_useBangumi) {
          for (final item in _analyzer!.works) {
            if (item == work || item.volumes.contains(volume)) {
              _clearMatch(item);
            }
          }
        }
      } else {
        work.title = result.title;
        work.author = result.author;
        work.move = false;
        work.create = false;
        work.suggested = false;
        if (_useBangumi) _clearMatch(work);
      }
      _recompile();
    });
  }

  void _clearMatch(OrganizationWork work) {
    work.metadata = null;
    work.metadataSource = null;
    work.requireMatchedMetadata = true;
    work.metadataStatus = OrganizationMetadataStatus.pending;
    work.create = false;
    work.review = true;
  }

  Future<void> _serial(OrganizationWork work, OrganizationVolume volume) async {
    final value = await showDialog<({String serial, String? unit})>(
      context: context,
      builder: (context) =>
          _VolumeNumberDialog(volume, smartLayout: work.smartLayout),
    );
    if (!mounted || value == null) return;
    setState(() {
      if (_analyzer!.setSerial(work, volume, value.serial, unit: value.unit)) {
        _recompile();
      }
    });
  }

  String get _actionNames => [
    if (_proposals.any((p) => p.work.smartLayout))
      'Smart AI organization'.tl
    else ...[
      if (_renameFiles) 'Standardize file names'.tl,
      if (_groupByTitle) 'Group by title'.tl,
      if (_groupByTitle && _groupEditions)
        'Group editions in one work folder'.tl,
    ],
    if (_createMetadata)
      _useBangumi ? 'Match with Bangumi'.tl : 'Add missing metadata'.tl,
  ].join(' · ');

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
    final connectBangumi = _useLayout && !BangumiService().isConnected;
    final modern = context.modernTheme != null;
    final text = Theme.of(context).textTheme;
    final colors = context.colorScheme;
    final optionPadding = modern
        ? EdgeInsets.zero
        : const EdgeInsets.symmetric(horizontal: 16, vertical: 8);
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
        ModernPanel(
          child: SettingsRows(
            children: [
              ListTile(
                leading: Icon(Icons.folder_open, color: colors.primary),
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
              if (_loadingProfile)
                const LinearProgressIndicator()
              else
                ListTile(
                  leading: Icon(
                    profile == null
                        ? Icons.rule_folder_outlined
                        : Icons.auto_awesome_outlined,
                    color: colors.primary,
                  ),
                  title: Text(
                    profile == null
                        ? 'Local rules'.tl
                        : _useLayout
                        ? 'Smart AI organization'.tl
                        : 'AI identification'.tl,
                  ),
                  subtitle: Text(
                    [
                      if (profile != null)
                        '${profile.name} · ${profile.model} · ${profile.baseUrl.host}'
                      else if (_profiles.isEmpty)
                        'Add AI service'.tl
                      else
                        'Choose an AI service for this scan'.tl,
                      if (_useLayout)
                        'Group files from different folders by title and format. For example, Night/PDF/@volume.pdf or Night/EPUB/@episodes.epub.'
                            .tlParams({'volume': '第01卷', 'episodes': '第51-55话'})
                      else if (_hasActions)
                        _actionNames,
                    ].join('\n'),
                  ),
                  trailing: profile == null
                      ? const Icon(Icons.arrow_right)
                      : null,
                  onTap: profile == null
                      ? () => _toggleAi(true, choose: true)
                      : null,
                ),
              if (_useBangumi || _useLayout)
                ListTile(
                  leading: Icon(
                    Icons.library_books_outlined,
                    color: colors.primary,
                  ),
                  title: Text(
                    _useBangumi ? 'Match with Bangumi'.tl : 'Metadata file'.tl,
                  ),
                  subtitle: Text(
                    connectBangumi
                        ? [
                            if (_createMetadata)
                              'Basic title and author only'.tl,
                            'Connect Bangumi to look up metadata.'.tl,
                          ].join('\n')
                        : _useBangumi
                        ? switch (_existingMetadata) {
                            ExistingMetadataPolicy.keep =>
                              'Add missing authors, summaries and tags to new metadata files. Keep existing files.'
                                  .tl,
                            ExistingMetadataPolicy.basicOnly =>
                              'Create missing metadata and enrich title-only files. Originals are backed up as .bak.'
                                  .tl,
                            ExistingMetadataPolicy.enrich =>
                              'Enrich existing metadata and keep a backup'.tl,
                          }
                        : _createMetadata
                        ? 'Basic title and author only'.tl
                        : 'Keep existing metadata. Enable matching in Advanced to add details.'
                              .tl,
                  ),
                  trailing: connectBangumi
                      ? const Icon(Icons.arrow_right)
                      : null,
                  onTap: connectBangumi ? () => _toggleBangumi(true) : null,
                ),
            ],
          ),
        ),
        ModernPanel(
          child: ExpansionTile(
            key: const ValueKey('organization-advanced'),
            leading: Icon(Icons.tune, color: colors.primary),
            title: Text('Advanced'.tl),
            subtitle: Text('File names, folders, AI and metadata'.tl),
            shape: modern ? const Border() : null,
            children: [
              SettingsRows(
                children: [
                  CheckboxListTile(
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _renameFiles,
                    title: Text('Standardize file names'.tl),
                    onChanged: (value) => setState(() => _renameFiles = value!),
                  ),
                  if (_renameFiles && !_useLayout)
                    Padding(
                      padding: optionPadding,
                      child: _option(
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
                    ),
                  CheckboxListTile(
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _groupByTitle,
                    title: Text('Group by title'.tl),
                    subtitle: Text(
                      _groupByTitle
                          ? _renameFiles
                                ? 'Move volumes, matching covers and metadata into a folder for each title.'
                                      .tl
                                : 'Keep comic file names. Matching covers and metadata move with the comics.'
                                      .tl
                          : 'Keep files in their current folders.'.tl,
                    ),
                    onChanged: (value) =>
                        setState(() => _groupByTitle = value!),
                  ),
                  if (_groupByTitle)
                    CheckboxListTile(
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _groupEditions,
                      title: Text('Group editions in one work folder'.tl),
                      subtitle: Text(
                        'Use explicit edition labels such as color or regional editions to keep versions separate.'
                            .tl,
                      ),
                      onChanged: (value) =>
                          setState(() => _groupEditions = value!),
                    ),
                  if (_groupByTitle && _renameFiles && profile != null)
                    SwitchListTile(
                      title: Text('Smart AI organization'.tl),
                      subtitle: Text(
                        'Organize volumes and episodes into format folders across the selected location.'
                            .tl,
                      ),
                      value: _smartLayout,
                      onChanged: (value) =>
                          setState(() => _smartLayout = value),
                    ),
                  CheckboxListTile(
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _createMetadata,
                    title: Text('Add missing metadata'.tl),
                    subtitle: Text(
                      _createMetadata
                          ? 'Creating metadata prevents undo for this entire batch, including moves and renames.'
                                .tl
                          : 'Create missing metadata files with the title and author. Keep existing files.'
                                .tl,
                      style: _createMetadata
                          ? TextStyle(color: colors.error)
                          : null,
                    ),
                    onChanged: (value) =>
                        setState(() => _createMetadata = value!),
                  ),
                  if (_createMetadata) ...[
                    SwitchListTile(
                      title: Text('Match with Bangumi'.tl),
                      subtitle: Text(
                        _matchBangumi
                            ? 'Look up authors, summaries, tags and subject IDs. Unmatched works are skipped.'
                                  .tl
                            : 'Off uses basic titles and authors only. Turn on to look up full details.'
                                  .tl,
                      ),
                      value: _matchBangumi,
                      onChanged: _toggleBangumi,
                    ),
                    if (_matchBangumi)
                      Padding(
                        padding: optionPadding,
                        child: _option(
                          'Existing metadata'.tl,
                          _existingMetadata,
                          {
                            ExistingMetadataPolicy.keep:
                                'Keep all existing metadata'.tl,
                            ExistingMetadataPolicy.basicOnly:
                                'Back up and enrich basic files only'.tl,
                            ExistingMetadataPolicy.enrich:
                                'Enrich existing metadata and keep a backup'.tl,
                          },
                          (value) => setState(() => _existingMetadata = value),
                        ),
                      ),
                    if (_matchBangumi)
                      SwitchListTile(
                        value: _chooseLookups,
                        title: Text('Choose works before lookup'.tl),
                        onChanged: (value) =>
                            setState(() => _chooseLookups = value),
                      ),
                  ],
                  if (!_loadingProfile) ...[
                    SwitchListTile(
                      value: profile != null,
                      title: Text('AI identification'.tl),
                      subtitle: Text(
                        _profiles.isEmpty
                            ? 'Use local rules or turn this on to add an AI service.'
                                  .tl
                            : profile == null
                            ? 'Local rules · No AI requests'.tl
                            : 'AI requests may incur charges.'.tl,
                      ),
                      onChanged: _toggleAi,
                    ),
                    if (profile != null) ...[
                      Padding(
                        padding: optionPadding,
                        child: _option(
                          'Use for this scan'.tl,
                          profile.id,
                          {for (final item in _profiles) item.id: item.name},
                          (id) => setState(() {
                            _temporaryProfile = _profiles.firstWhere(
                              (p) => p.id == id,
                            );
                          }),
                          key: ValueKey(profile.id),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 6,
                        ),
                        child: Text(
                          '${profile.baseUrl.host} · ${profile.model}',
                          style: text.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (!_useLayout)
                        Padding(
                          padding: optionPadding,
                          child: _option(
                            'Titles to analyze'.tl,
                            _aiScope,
                            {
                              OrganizationAiScope.uncertain:
                                  'Uncertain titles only'.tl,
                              OrganizationAiScope.all: 'All eligible titles'.tl,
                            },
                            (value) => setState(() => _aiScope = value),
                          ),
                        ),
                      SwitchListTile(
                        value: _chooseNames,
                        title: Text('Choose names before sending'.tl),
                        onChanged: (value) =>
                            setState(() => _chooseNames = value),
                      ),
                    ],
                    ListTile(
                      leading: Icon(Icons.dns_outlined, color: colors.primary),
                      title: Text('AI services'.tl),
                      subtitle: Text(
                        'Manage services and the default selection.'.tl,
                      ),
                      trailing: const Icon(Icons.arrow_right),
                      onTap: _settings,
                    ),
                  ],
                ],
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
    final selected =
        await showDialog<({OrganizationVolume volume, bool serial})>(
          context: context,
          builder: (context) => _OrganizationFilesDialog(
            files: files,
            groupByTitle: _groupByTitle,
            renameFiles: _renameFiles,
            plan: plan,
          ),
        );
    if (!mounted || selected == null || plan == null) return;
    if (selected.serial) {
      await _serial(plan.work, selected.volume);
    } else {
      await _edit(plan, selected.volume);
    }
  }

  Widget _workTile(OrganizationProposal plan) {
    final work = plan.work;
    final editions = {
      for (final volume in work.volumes)
        if (volume.edition.isNotEmpty) volume.edition,
    };
    final blocked = plan.conflicts.isNotEmpty;
    final metadata =
        plan.selectedMetadata ?? (work.smartLayout ? plan.metadata : null);
    final selected = work.move || work.create;
    final canSelect = _allowMove(plan) || _allowCreate(plan);
    final partial =
        selected &&
        work.move != work.create &&
        _allowMove(plan) &&
        _allowCreate(plan);
    final conflicts = {...plan.conflicts, ...plan.moveConflicts};
    final ai = work.analyzedByAi;
    final target = _allowMove(plan) && (work.move || !work.create)
        ? work.smartLayout
              ? plan.destinationDirectory
              : plan.moves.first.destination
        : metadata?.destination;
    final lookupStatus = switch (work.metadataStatus) {
      OrganizationMetadataStatus.matched => 'Bangumi matched'.tl,
      OrganizationMetadataStatus.noMatch => 'No reliable Bangumi match'.tl,
      OrganizationMetadataStatus.failed => 'Bangumi lookup failed'.tl,
      OrganizationMetadataStatus.kept => 'Metadata left unchanged'.tl,
      OrganizationMetadataStatus.pending => 'Bangumi lookup pending'.tl,
      null => null,
    };
    final warnings = [
      if (ai)
        work.smartLayout ? 'Smart AI organization'.tl : 'AI identification'.tl,
      ?lookupStatus,
      if (work.volumes.length > 1)
        '@count volumes'.tlParams({'count': work.volumes.length}),
      ...editions,
      if (conflicts.isNotEmpty) 'Conflict'.tl,
      if (plan.duplicate) 'Possible duplicate'.tl,
      if (plan.missingNumbers.isNotEmpty) 'Missing volumes'.tl,
      if (work.review) 'Needs review'.tl,
      if (partial) work.create ? 'Create metadata'.tl : 'Move or rename'.tl,
      if (work.author.isNotEmpty) work.author,
      if (_matches(plan, _Filter.unchanged)) 'No changes'.tl,
    ];
    return ExpansionTile(
      key: PageStorageKey(work.id),
      shape: context.modernTheme == null ? null : const Border(),
      leading: canSelect
          ? Checkbox(
              tristate: partial,
              value: partial ? null : selected,
              onChanged: (_) => setState(() => _select(plan, !selected)),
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
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (warnings.isNotEmpty)
            Text(
              warnings.join(' · '),
              style: TextStyle(
                color: conflicts.isNotEmpty
                    ? context.colorScheme.error
                    : ai || work.review
                    ? context.colorScheme.primary
                    : null,
              ),
            ),
          Text(
            target == null ? work.directory : '→ $target',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (work.smartLayout) _LayoutSummary(plan: plan),
        if (ai) _RecognitionDetails(work: work),
        if (work.metadataStatus != null &&
            work.metadataStatus != OrganizationMetadataStatus.matched &&
            work.metadataStatus != OrganizationMetadataStatus.kept)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              icon: const Icon(Icons.manage_search_outlined),
              label: Text('Match with Bangumi'.tl),
              onPressed: () => _retryMetadata(plan),
            ),
          ),
        Wrap(
          children: [
            TextButton.icon(
              onPressed: () => _edit(plan),
              icon: const Icon(Icons.edit_outlined),
              label: Text('Edit comic details'.tl),
            ),
            TextButton.icon(
              onPressed: () => _showFiles(work.files.toList(), plan),
              icon: const Icon(Icons.folder_open),
              label: Text(
                work.volumes.isNotEmpty &&
                        (_renameFiles || _groupByTitle && work.canRegroup)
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
            key: const PageStorageKey('duplicate-volumes'),
          ),
        if (plan.missingNumbers.isNotEmpty)
          SelectableText(
            'Missing volumes: @numbers'.tlParams({
              'numbers': plan.missingNumbers.join(', '),
            }),
            key: const PageStorageKey('missing-volumes'),
          ),
        if (conflicts.isNotEmpty) ...[
          Text(
            blocked || metadata == null
                ? 'Conflicting or unsafe paths will be skipped.'.tl
                : 'Moves are blocked. You can still add missing metadata at the original location.'
                      .tl,
            style: TextStyle(color: context.colorScheme.error),
          ),
          SelectableText(
            conflicts.join('\n'),
            key: const PageStorageKey('path-conflicts'),
          ),
          if (!_renameFiles && _groupByTitle && plan.moveConflicts.isNotEmpty)
            Text(
              'If the original names prevent grouping, try standardizing file names.'
                  .tl,
            ),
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
          for (final change
              in plan.moves
                  .where(
                    (move) =>
                        !work.create || move.source != work.metadataSource,
                  )
                  .take(3))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: SelectableText(
                '${change.source!.path}\n→ ${change.destination}',
                key: PageStorageKey(change.source!.path),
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
            title: Text(
              work.metadataSource == null
                  ? 'Create metadata'.tl
                  : 'Back up and enrich metadata'.tl,
            ),
            subtitle: Text(
              [
                if (work.metadataSource case final source?)
                  '${source.path} → ${source.path}.bak',
                metadata.destination,
                if (plan.selectedMetadata == null)
                  'Select the file moves to create metadata in the new folder.'
                      .tl,
                if (!_canWriteMetadata(plan)) 'Preview only'.tl,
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
    _Filter.ai => item.work.analyzedByAi,
    _Filter.bangumi => item.work.metadata != null,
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
    int aiCount,
  ) {
    final retained = _analyzer!.retained;
    final labels = {
      _Filter.all: 'All'.tl,
      _Filter.selected: 'Selected'.tl,
      _Filter.ai: 'AI identification'.tl,
      _Filter.bangumi: 'Bangumi matched'.tl,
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
          Wrap(
            spacing: 12,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '@count works'.tlParams({'count': _proposals.length}),
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Text('@count files'.tlParams({'count': _fileCount})),
            ],
          ),
          const SizedBox(height: 4),
          if (aiCount > 0)
            Text(
              'Local only @local · AI-assisted @ai'.tlParams({
                'local': _proposals.length - aiCount,
                'ai': aiCount,
              }),
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: context.colorScheme.primary,
              ),
            ),
          Text(
            [
              '${widget.library.name} · ${_directory ?? widget.library.directories.join(', ')}',
              _actionNames,
              _analysis!,
            ].join('\n'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (aiCount > 0)
            Text(
              'Expand a work to compare the local result with AI suggestions.'
                  .tl,
            ),
          if (_failedBatches > 0)
            Text(
              '@count AI batches skipped'.tlParams({'count': _failedBatches}),
            ),
          if (_batchFailure case final failure?) Text(failure),
          if (_proposals.any(
            (p) => p.work.review && (_allowMove(p) || _allowCreate(p)),
          ))
            Text('Review flagged works and check the ones to include.'.tl),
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
                  onPressed: !visible.any(_canSelectSafely)
                      ? null
                      : () => setState(() => _selectSafe(visible)),
                  child: Text('Select safe matches'.tl),
                ),
                TextButton(
                  onPressed:
                      !visible.any((plan) => plan.work.move || plan.work.create)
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

  String? _scanHint(bool reviewing, int count) {
    if (_error != null || _loadingProfile) return null;
    if (!reviewing) {
      if (!_hasActions) return 'Choose at least one action to scan.'.tl;
      return [
        if (_profile != null)
          _chooseNames
              ? 'Review and select the names to send after scanning. AI requests may incur charges.'
                    .tl
              : 'Organize sends file and nearby folder names to AI. Charges may apply.'
                    .tl,
        if (_useBangumi)
          _chooseLookups
              ? 'Choose works before lookup'.tl
              : 'Bangumi will look up titles and author names.'.tl,
        'Cloud files change only after you confirm the list.'.tl,
      ].join('\n');
    }
    if (_proposals.isEmpty || count != 0) return null;
    if (_proposals.any((plan) => _allowMove(plan) || _allowCreate(plan))) {
      return 'Check a work to preview its changes.'.tl;
    }
    if (_proposals.any((plan) => _matches(plan, _Filter.conflict))) {
      return 'Expand a conflicting work to check its paths.'.tl;
    }
    if (_failedBatches > 0) {
      return 'Some AI requests failed. Rescan to retry.'.tl;
    }
    final statuses = _proposals.map((plan) => plan.work.metadataStatus).toSet();
    if (statuses.contains(OrganizationMetadataStatus.failed) ||
        statuses.contains(OrganizationMetadataStatus.noMatch)) {
      final reason = statuses.contains(OrganizationMetadataStatus.failed)
          ? 'Bangumi lookup failed'.tl
          : 'No reliable Bangumi match'.tl;
      return '$reason · ${'Expand a work to retry.'.tl}';
    }
    if (statuses.contains(OrganizationMetadataStatus.pending)) {
      return 'Expand a work to review it and match with Bangumi.'.tl;
    }
    if (_proposals.any((plan) => plan.work.review || plan.duplicate)) {
      return 'No changes yet. Expand flagged works to review them.'.tl;
    }
    return 'No changes needed with the current settings.'.tl;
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
    var aiCount = 0;
    for (final plan in _proposals) {
      if (plan.work.analyzedByAi) aiCount++;
      if (_matches(plan, _Filter.selected)) {
        selected++;
        count += plan.selected.length;
      }
    }
    final hidden = visible.length == _proposals.length
        ? 0
        : selected - visible.where((p) => _matches(p, _Filter.selected)).length;
    final hint = _scanHint(reviewing, count);
    return PopScope(
      canPop: !_executing && !reviewing && _token == null,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop || _executing) return;
        if (_token != null) {
          _cancelScan();
          return;
        }
        if (reviewing && progress == null && await _discard() && mounted) {
          setState(_clearPlan);
        }
      },
      child: Scaffold(
        appBar: Appbar(
          title: Text('Cloud file organization'.tl),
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
                          if (ModalRoute.isCurrentOf(context) != false)
                            const CircularProgressIndicator(),
                          const SizedBox(height: 16),
                          Text(
                            canceling
                                ? 'Canceling… Waiting for the current request to finish.'
                                      .tl
                                : progress,
                          ),
                          if (_token != null &&
                              !canceling &&
                              ModalRoute.isCurrentOf(context) != false)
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
                                          child: _summary(
                                            matches,
                                            visible,
                                            aiCount,
                                          ),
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
                                  if (hint != null)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                      ),
                                      child: Text(
                                        hint,
                                        textAlign: TextAlign.center,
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
                                            : _loadingProfile || !_hasActions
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
                                              : 'Organize'.tl,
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
