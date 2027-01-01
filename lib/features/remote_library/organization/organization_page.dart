import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import 'organization_analyzer.dart';
import 'organization_history.dart';
import 'organization_plan.dart';
import 'organization_session.dart';

class RemoteOrganizationPage extends StatefulWidget {
  const RemoteOrganizationPage({super.key, required this.library});
  final RemoteLibrary library;

  @override
  State<RemoteOrganizationPage> createState() => _RemoteOrganizationPageState();
}

String _message(Object error) => switch (error) {
  FormatException() => error.message,
  StateError() => error.message,
  RemoteStorageException() => error.message,
  _ => 'Unable to complete the operation. Please try again.'.tl,
};

class _RemoteOrganizationPageState extends State<RemoteOrganizationPage> {
  OrganizationMode _mode = OrganizationMode.metadata;
  String? _directory;
  AiProfile? _profile;
  bool _useAi = true;
  bool _loadingProfile = true;
  CancelToken? _token;
  OrganizationSession? _session;
  OrganizationAnalyzer? _analyzer;
  List<OrganizationProposal> _proposals = [];
  ({bool create, bool move}) _capabilities = (create: false, move: false);
  String? _progress;
  String? _error;
  String? _result;
  bool _executing = false;
  bool _aiUsed = false;

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  @override
  void dispose() {
    _token?.cancel();
    _session?.dispose();
    super.dispose();
  }

  Future<void> _loadProfile() async {
    try {
      final profile = await AiService.instance.activeProfile();
      if (mounted) setState(() => _profile = profile);
    } catch (error) {
      if (mounted) {
        setState(() {
          _profile = null;
          _error = _message(error);
        });
      }
    } finally {
      if (mounted) setState(() => _loadingProfile = false);
    }
  }

  void _clearPlan() {
    _analyzer = null;
    _proposals = [];
    _error = null;
    _result = null;
    _session?.dispose();
    _session = null;
  }

  Future<void> _scope() async {
    final choice = await context.to<String>(
      () => _ScopePage(library: widget.library),
    );
    if (!mounted || choice == null) return;
    setState(() {
      _clearPlan();
      _directory = choice.isEmpty ? null : choice;
    });
  }

  Future<void> _settings() async {
    await context.to<void>(() => const Material(child: AiSettingsPage()));
    if (!mounted) return;
    setState(() {
      _clearPlan();
      _loadingProfile = true;
    });
    await _loadProfile();
  }

  Future<void> _history() async {
    await context.to<void>(
      () => OrganizationHistoryPage(library: widget.library),
    );
    if (mounted && _analyzer != null) setState(_clearPlan);
  }

  void _update(String progress) {
    if (mounted) setState(() => _progress = progress);
  }

  bool _canMove(OrganizationProposal plan) =>
      _capabilities.move &&
      plan.moves.every((change) => _session!.canMove(change.source!));

  Future<void> _scan() async {
    final token = CancelToken();
    final roots = _directory == null
        ? widget.library.directories
        : [_directory!];
    setState(() {
      _clearPlan();
      _progress = 'Scanning folders…'.tl;
      _token = token;
      _aiUsed = false;
    });
    try {
      final session = _session = OrganizationSession(widget.library);
      final entries = await session.scan(
        roots,
        cancelToken: token,
        onProgress: (count) =>
            _update('Scanning folders… @count'.tlParams({'count': count})),
      );
      if (!mounted || token.isCancelled) return;
      _capabilities = await session.capabilities();
      if (!mounted || token.isCancelled) return;
      final analyzer = OrganizationAnalyzer(
        entries,
        roots,
        widget.library.directories,
      );
      final profile = _profile;
      if (_useAi && profile != null && analyzer.works.isNotEmpty) {
        _update('Analyzing comic titles…'.tl);
        try {
          await analyzer.suggest(profile, token, _mode, (done, total) {
            _update(
              'Analyzing comic titles… @done/@total'.tlParams({
                'done': done,
                'total': total,
              }),
            );
          });
          _aiUsed = true;
        } catch (_) {
          if (!mounted || token.isCancelled) return;
          var local = false;
          await showConfirmDialog(
            context: context,
            title: 'AI analysis failed'.tl,
            content:
                'The request failed or the reply was invalid. Discard all AI suggestions and preview local rules?'
                    .tl,
            confirmText: 'Use local rules',
            onConfirm: () => local = true,
          );
          if (!local) return;
        }
      }
      if (!mounted || token.isCancelled) return;
      _analyzer = analyzer;
      _proposals = analyzer.compile(_mode);
      for (final item in _proposals) {
        if (item.duplicate || item.work.review || item.conflicts.isNotEmpty) {
          continue;
        }
        final previewOnly = !_capabilities.create && !_capabilities.move;
        item.work.move =
            item.moves.isNotEmpty && (previewOnly || _canMove(item));
        item.work.create =
            (_capabilities.create || previewOnly) &&
            item.selectedMetadata != null;
      }
    } catch (error) {
      if (mounted && !token.isCancelled) _error = _message(error);
    } finally {
      if (mounted) {
        setState(() {
          _progress = null;
          _token = null;
          if (_analyzer == null) {
            _session?.dispose();
            _session = null;
          }
        });
      }
    }
  }

  Future<void> _preview(List<OrganizationChange> changes) async {
    final session = _session!;
    setState(() {
      _progress = 'Simulating library scan…'.tl;
      _error = null;
    });
    try {
      final summary = await session.preview(changes);
      if (!mounted) return;
      final writable = changes.every(
        (change) => change.source == null
            ? _capabilities.create
            : _capabilities.move && session.canMove(change.source!),
      );
      final count = changes.where((change) => change.source != null).length;
      final books = session.previewBooks;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => ContentDialog(
          title: writable ? 'Apply selected changes?'.tl : 'Preview only'.tl,
          content: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(summary, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                Text(
                  writable
                      ? 'Move @move files and create @create metadata files. Existing files will not be overwritten.'
                            .tlParams({
                              'move': count,
                              'create': changes.length - count,
                            })
                      : 'Some selected files cannot be written safely on this storage. Deselect those changes to continue.'
                            .tl,
                ),
                const Divider(),
                SizedBox(
                  height: context.height * .34,
                  child: ListView.builder(
                    itemCount: books.length,
                    itemBuilder: (context, index) {
                      final book = books[index];
                      final editions = <String, int>{};
                      for (final volume in book.volumes) {
                        editions.update(
                          volume.edition,
                          (value) => value + 1,
                          ifAbsent: () => 1,
                        );
                      }
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(book.title),
                        subtitle: Text(
                          [
                            for (final edition in editions.entries)
                              '@title · @count volumes'.tlParams({
                                'title': edition.key.isEmpty
                                    ? book.title
                                    : edition.key,
                                'count': edition.value,
                              }),
                            book.archive ?? book.metadataPath,
                          ].join('\n'),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => context.pop(false),
              child: Text('Cancel'.tl),
            ),
            if (writable)
              FilledButton(
                onPressed: () => context.pop(true),
                child: Text('Apply changes'.tl),
              ),
          ],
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
      if (mounted) _result = result;
    } catch (error) {
      if (mounted) _error = _message(error);
    } finally {
      if (mounted) {
        setState(() {
          if (_executing && session.needsRescan) {
            _analyzer = null;
            _proposals = [];
            _session?.dispose();
            _session = null;
          }
          _progress = null;
          _executing = false;
        });
      }
    }
  }

  Future<void> _edit(
    OrganizationWork work, [
    OrganizationVolume? volume,
  ]) async {
    final regroup = volume != null;
    var value = work.title;
    var author = work.author;
    final title = regroup ? 'Assign to work'.tl : 'Edit comic details'.tl;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          final valid = validOrganizationTitle(value.trim());
          return ContentDialog(
            title: title,
            content: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (regroup) ...[
                    Text(volume.file.name),
                    Text(
                      'Enter an existing or new title in this folder. Matching attachments will move with the file.'
                          .tl,
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextFormField(
                    initialValue: work.title,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: 'Title'.tl,
                      errorText: valid ? null : 'Enter a valid file name.'.tl,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (text) => update(() => value = text),
                  ),
                  if (!regroup) ...[
                    const SizedBox(height: 12),
                    TextFormField(
                      initialValue: author,
                      maxLength: 80,
                      decoration: InputDecoration(
                        labelText: 'Author'.tl,
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (text) => author = text,
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => context.pop(),
                child: Text('Cancel'.tl),
              ),
              FilledButton(
                onPressed: valid ? () => context.pop(true) : null,
                child: Text('Save'.tl),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || saved != true) return;
    setState(() {
      if (regroup) {
        _analyzer!.reassign(work, volume, value.trim());
      } else {
        work.title = value.trim();
        work.author = author.trim();
        work.move = false;
        work.create = false;
        work.suggested = false;
      }
      _proposals = _analyzer!.compile(_mode);
      for (final item in _proposals) {
        if (item.conflicts.isNotEmpty || item.duplicate) {
          item.work.move = item.work.create = false;
        }
      }
      _error = null;
    });
  }

  Widget _settingsPanel() {
    final profile = _profile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          leading: const Icon(Icons.folder_open),
          title: Text(_directory ?? 'Entire library'.tl),
          subtitle: Text(widget.library.name),
          trailing: const Icon(Icons.arrow_right),
          onTap: _scope,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: DropdownButtonFormField<OrganizationMode>(
            initialValue: _mode,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: 'Organization mode'.tl,
              border: const OutlineInputBorder(),
            ),
            items: [
              DropdownMenuItem(
                value: OrganizationMode.metadata,
                child: Text('Add missing metadata only'.tl),
              ),
              DropdownMenuItem(
                value: OrganizationMode.rename,
                child: Text('Standardize file names'.tl),
              ),
              DropdownMenuItem(
                value: OrganizationMode.full,
                child: Text('Organize into work folders'.tl),
              ),
            ],
            onChanged: (value) {
              if (value == null || value == _mode) return;
              setState(() {
                _clearPlan();
                _mode = value;
              });
            },
          ),
        ),
        ListTile(
          leading: const Icon(Icons.auto_awesome_outlined),
          title: Text(
            profile == null ? 'No AI service configured'.tl : profile.name,
          ),
          subtitle: Text(
            profile?.model ??
                'You can preview local rules or configure an AI service.'.tl,
          ),
          trailing: const Icon(Icons.arrow_right),
          onTap: _loadingProfile ? null : _settings,
        ),
        if (profile != null)
          SwitchListTile(
            title: Text('Use AI to identify comics'.tl),
            subtitle: Text(
              'Only comic file names, nearby folder names and temporary labels are sent. File contents and account details stay private.'
                  .tl,
            ),
            value: _useAi,
            onChanged: (value) => setState(() {
              _clearPlan();
              _useAi = value;
            }),
          ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: FilledButton.icon(
            style: actionButtonStyle,
            onPressed: _loadingProfile ? null : _scan,
            icon: const Icon(Icons.manage_search),
            label: Text(
              profile != null && _useAi
                  ? 'Analyze and preview'.tl
                  : 'Preview local rules'.tl,
            ),
          ),
        ),
      ],
    );
  }

  Widget _workTile(OrganizationProposal plan) {
    final work = plan.work;
    final blocked = plan.conflicts.isNotEmpty;
    final metadata = plan.selectedMetadata;
    final selected = work.move || work.create;
    final canSelect = !blocked && (plan.moves.isNotEmpty || metadata != null);
    final warnings = [
      if (blocked) 'Conflict'.tl,
      if (plan.duplicate) 'Possible duplicate'.tl,
      if (work.review) 'Needs review'.tl,
      if (work.suggested) 'AI suggestion'.tl,
      if (work.author.isNotEmpty) work.author,
      if (plan.moves.isEmpty && metadata == null && !blocked) 'No changes'.tl,
    ];
    return ExpansionTile(
      key: ValueKey(work.id),
      leading: canSelect
          ? Checkbox(
              value: selected,
              onChanged: (value) => setState(() {
                work.move = value! && plan.moves.isNotEmpty;
                work.create = value && plan.selectedMetadata != null;
              }),
            )
          : Icon(
              blocked
                  ? Icons.warning_amber
                  : work.images.isEmpty
                  ? Icons.menu_book
                  : Icons.collections_outlined,
              color: blocked ? context.colorScheme.error : null,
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
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: TextButton.icon(
            onPressed: () => _edit(work),
            icon: const Icon(Icons.edit_outlined),
            label: Text('Edit comic details'.tl),
          ),
        ),
        if (blocked)
          Text(
            'Conflicting or unsafe paths will be skipped.'.tl,
            style: TextStyle(color: context.colorScheme.error),
          ),
        for (final path in plan.conflicts.take(8)) Text(path),
        if (plan.moves.isNotEmpty)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: work.move,
            title: Text(
              'Move or rename @count files'.tlParams({
                'count': plan.moves.length,
              }),
            ),
            subtitle: _canMove(plan) ? null : Text('Preview only'.tl),
            onChanged: blocked
                ? null
                : (value) => setState(() {
                    work.move = value!;
                    if (plan.selectedMetadata == null) work.create = false;
                  }),
          ),
        if (metadata != null)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: work.create,
            title: Text('Create metadata'.tl),
            subtitle: Text(
              [
                metadata.destination,
                if (!_capabilities.create) 'Preview only'.tl,
              ].join('\n'),
            ),
            onChanged: blocked
                ? null
                : (value) => setState(() => work.create = value!),
          ),
        if (metadata != null) SelectableText(metadata.content!),
        if (_mode == OrganizationMode.full && work.canRegroup)
          for (final volume in work.volumes.take(8))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(volume.file.name),
              trailing: IconButton(
                icon: const Icon(Icons.drive_file_move_outline),
                tooltip: 'Assign to work'.tl,
                onPressed: () => _edit(work, volume),
              ),
            ),
        if (plan.moves.isEmpty &&
            (!work.canRegroup || _mode != OrganizationMode.full))
          for (final file in work.files.take(8)) Text(file.path),
        for (final change in plan.moves.take(8))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Text('${change.source!.path}\n→ ${change.destination}'),
          ),
        if (plan.moves.length > 8 || work.files.length > 8)
          TextButton(
            onPressed: () => _showFiles(
              work.files.toList(),
              plan.moves,
              work: _mode == OrganizationMode.full && work.canRegroup
                  ? work
                  : null,
            ),
            child: Text('View all files'.tl),
          ),
      ],
    );
  }

  Future<void> _showFiles(
    List<RemoteEntry> files,
    List<OrganizationChange> moves, {
    OrganizationWork? work,
  }) async {
    final volumes = {
      if (work != null)
        for (final volume in work.volumes) volume.file.path: volume,
    };
    final paths = {
      for (final change in moves) change.source!.path: change.destination,
    };
    final selected = await showDialog<OrganizationVolume>(
      context: context,
      builder: (context) => ContentDialog(
        title: '@count files'.tlParams({'count': files.length}),
        content: SizedBox(
          height: context.height * .6,
          width: 480,
          child: ListView.builder(
            itemCount: files.length,
            itemBuilder: (context, index) {
              final path = files[index].path;
              final destination = paths[path];
              return ListTile(
                title: Text(path),
                subtitle: destination == null ? null : Text('→ $destination'),
                trailing: volumes.containsKey(path)
                    ? IconButton(
                        icon: const Icon(Icons.drive_file_move_outline),
                        tooltip: 'Assign to work'.tl,
                        onPressed: () => context.pop(volumes[path]),
                      )
                    : null,
              );
            },
          ),
        ),
      ),
    );
    if (mounted && selected != null && work != null) {
      await _edit(work, selected);
    }
  }

  Widget _summary() {
    final unknown = _analyzer!.retained;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(),
        ListTile(
          title: Text('@count works'.tlParams({'count': _proposals.length})),
          subtitle: Text(
            _aiUsed ? 'AI suggestions and local rules'.tl : 'Local rules'.tl,
          ),
          trailing: TextButton(
            onPressed: () => setState(() {
              for (final item in _proposals) {
                item.work.move = item.work.create = false;
              }
            }),
            child: Text('Deselect all'.tl),
          ),
        ),
        if (unknown.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: Text(
              '@count unassigned files will stay in place'.tlParams({
                'count': unknown.length,
              }),
            ),
            trailing: const Icon(Icons.arrow_right),
            onTap: () => _showFiles(unknown, const []),
          ),
        if (!_capabilities.move || !_capabilities.create)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              'Unsupported changes are available for preview only.'.tl,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final changes = [for (final item in _proposals) ...item.selected];
    return PopScope(
      canPop: !_executing,
      child: Scaffold(
        appBar: Appbar(
          title: Text('AI organization'.tl),
          actions: [
            IconButton(
              tooltip: 'Organization history'.tl,
              onPressed: progress == null ? _history : null,
              icon: const Icon(Icons.history),
            ),
          ],
        ),
        body: SafeArea(
          child: progress != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(),
                      const SizedBox(height: 16),
                      Text(progress),
                      if (_token != null)
                        TextButton(
                          onPressed: () => _token?.cancel(),
                          child: Text('Cancel'.tl),
                        ),
                    ],
                  ),
                )
              : Column(
                  children: [
                    Expanded(
                      child: CustomScrollView(
                        slivers: [
                          SliverToBoxAdapter(child: _settingsPanel()),
                          if (_result != null)
                            SliverToBoxAdapter(
                              child: ListTile(
                                leading: const Icon(Icons.info_outline),
                                title: SelectableText(_result!),
                                onTap: _history,
                              ),
                            ),
                          if (_analyzer != null)
                            SliverToBoxAdapter(child: _summary()),
                          SliverList.builder(
                            itemCount: _proposals.length,
                            itemBuilder: (context, index) =>
                                _workTile(_proposals[index]),
                          ),
                        ],
                      ),
                    ),
                    if (_error != null)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: context.height * .2,
                        ),
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                            _error!,
                            style: TextStyle(color: context.colorScheme.error),
                          ),
                        ),
                      ),
                    if (_proposals.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: FilledButton.icon(
                          style: actionButtonStyle,
                          onPressed: changes.isEmpty
                              ? null
                              : () => _preview(changes),
                          icon: const Icon(Icons.preview_outlined),
                          label: Text(
                            'Preview @count changes'.tlParams({
                              'count': changes.length,
                            }),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
  }
}

/// 通用网盘选择器从账号根目录开始，这里仅列出当前库配置的目录及其子目录。
class _ScopePage extends StatefulWidget {
  const _ScopePage({required this.library});
  final RemoteLibrary library;

  @override
  State<_ScopePage> createState() => _ScopePageState();
}

class _ScopePageState extends State<_ScopePage> {
  late final _session = OrganizationSession(widget.library);
  final _path = <String>[];
  Future<List<RemoteEntry>>? _listing;

  @override
  void dispose() {
    _session.dispose();
    super.dispose();
  }

  void _open(String? directory) => setState(() {
    if (directory == null) {
      _path.removeLast();
    } else {
      _path.add(directory);
    }
    _listing = _path.isEmpty ? null : _session.listDirectories(_path.last);
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: Appbar(title: Text('Select Remote Directory'.tl)),
    body: SafeArea(
      child: Column(
        children: [
          if (_path.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.arrow_upward),
              title: Text('Parent directory'.tl),
              onTap: () => _open(null),
            ),
          ListTile(
            leading: const Icon(Icons.folder_open),
            title: Text(_path.lastOrNull ?? 'Entire library'.tl),
            trailing: FilledButton(
              style: actionButtonStyle,
              onPressed: () => context.pop(_path.lastOrNull ?? ''),
              child: Text('Select'.tl),
            ),
          ),
          const Divider(),
          Expanded(
            child: FutureBuilder(
              future: _listing,
              builder: (context, snapshot) {
                if (_path.isNotEmpty) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.hasError) {
                    return Center(child: Text(_message(snapshot.error!)));
                  }
                }
                final paths = _path.isEmpty
                    ? widget.library.directories
                    : snapshot.data!.map((entry) => entry.path).toList();
                if (paths.isEmpty) {
                  return Center(child: Text('No subfolders'.tl));
                }
                return ListView.builder(
                  itemCount: paths.length,
                  itemBuilder: (context, index) => ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(paths[index]),
                    trailing: const Icon(Icons.arrow_right),
                    onTap: () => _open(paths[index]),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}
