import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import 'organization_log.dart';
import 'organization_plan.dart';
import 'organization_session.dart';

typedef _Source = ({RemoteLibrary library, String label});
typedef _LogFile = ({_Source source, File file});

class OrganizationHistoryPage extends StatefulWidget {
  const OrganizationHistoryPage({super.key, this.library});
  final RemoteLibrary? library;

  @override
  State<OrganizationHistoryPage> createState() =>
      _OrganizationHistoryPageState();
}

class _OrganizationHistoryPageState extends State<OrganizationHistoryPage> {
  late Future<List<_LogFile>> _files = _load();
  bool _changed = false;
  _Source? _filter;

  Future<List<_LogFile>> _load() async {
    final storage = RemoteStorageAccounts.instance;
    final accounts = {for (final a in storage.accounts) a.id: a.name};
    final libraries = [
      if (widget.library case final library?)
        library
      else ...[
        ...storage.libraries,
        for (final account in accounts.entries)
          OrganizationFolder(
            accountId: account.key,
            name: account.value,
            directory: '/',
          ),
      ],
    ];
    final result = <_LogFile>[];
    for (final library in libraries) {
      final account = accounts[library.accountId];
      final label = library is OrganizationFolder
          ? 'Cloud folder · @account'.tlParams({
              'account': account ?? library.name,
            })
          : [library.name, ?account].join(' · ');
      final source = (library: library, label: label);
      final files = await OrganizationLog(library).files();
      for (final file in files) {
        result.add((source: source, file: file));
      }
    }
    return result..sort(
      (a, b) =>
          b.file.uri.pathSegments.last.compareTo(a.file.uri.pathSegments.last),
    );
  }

  void _refresh() => setState(() {
    _filter = null;
    _files = _load();
  });

  Future<void> _open(_LogFile item, OrganizationRecord record) async {
    final changed = await context.to<bool>(
      () => _RecordPage(item: item, record: record),
    );
    if (!mounted || changed == null) return;
    _changed |= changed;
    _refresh();
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_changed,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _changed) context.pop(true);
    },
    child: Scaffold(
      appBar: Appbar(
        title: Text('Organization history'.tl),
        actions: selectionBarActions(context, [
          IconButton(
            tooltip: 'Refresh'.tl,
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ]),
      ),
      body: SafeArea(
        child: PageContent(
          maxWidth: 900,
          child: FutureBuilder<List<_LogFile>>(
            future: _files,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: Text('Could not read organization history.'.tl),
                );
              }
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              final files = snapshot.data!;
              if (files.isEmpty) {
                return Center(child: Text('No organization history yet.'.tl));
              }
              final sources = files.map((item) => item.source).toSet().toList();
              final visible = _filter == null
                  ? files
                  : files.where((item) => item.source == _filter).toList();
              return Column(
                children: [
                  if (sources.length > 1)
                    ModernPanel(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                'Source'.tl,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              flex: 2,
                              child: Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: Select(
                                  current: _filter?.label ?? 'All sources'.tl,
                                  values: [
                                    'All sources'.tl,
                                    for (final s in sources) s.label,
                                  ],
                                  selectedIndex: _filter == null
                                      ? 0
                                      : sources.indexOf(_filter!) + 1,
                                  onTap: (i) => setState(
                                    () => _filter = i == 0
                                        ? null
                                        : sources[i - 1],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: visible.length,
                      itemBuilder: (context, index) {
                        final item = visible[index];
                        return ModernPanel(
                          key: ValueKey(item.file),
                          child: _HistoryItem(
                            item: item,
                            onOpen: (record) => _open(item, record),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
}

class _HistoryItem extends StatefulWidget {
  const _HistoryItem({required this.item, required this.onOpen});
  final _LogFile item;
  final ValueChanged<OrganizationRecord> onOpen;

  @override
  State<_HistoryItem> createState() => _HistoryItemState();
}

class _HistoryItemState extends State<_HistoryItem> {
  // 每次只解析一个摘要，滚动离屏的排队项不再启动解析。
  static Future<void>? _tail;
  late Future<OrganizationRecordSummary?> _summary = _enqueue();
  bool _loading = false;

  Future<OrganizationRecordSummary?> _enqueue() {
    final next = (_tail ?? Future<void>.value())
        .then<OrganizationRecordSummary?>((_) {
          if (!mounted) return null;
          return OrganizationRecord.summary(widget.item.file.path);
        });
    late final Future<void> tail;
    tail = next
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (identical(_tail, tail)) _tail = null;
        });
    _tail = tail;
    return next;
  }

  Future<void> _open(OrganizationRecordSummary summary) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final record = await OrganizationRecord.read(widget.item.file.path);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (record.length != summary.length ||
          record.modified != summary.modified) {
        context.showMessage(message: 'The log changed. Reopen the record.'.tl);
        _summary = _enqueue();
        return;
      }
      widget.onOpen(record);
    } catch (_) {
      if (mounted) {
        context.showMessage(message: 'Could not read organization history.'.tl);
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<OrganizationRecordSummary?>(
        future: _summary,
        builder: (context, snapshot) {
          final source = widget.item.source;
          if (snapshot.hasError) {
            return ListTile(
              title: Text('Could not read organization history.'.tl),
              subtitle: Text(source.label),
            );
          }
          final record = snapshot.data;
          if (record == null) {
            return const SizedBox(
              height: 88,
              child: Center(child: LinearProgressIndicator()),
            );
          }
          return ListTile(
            leading: Icon(
              record.undo
                  ? Icons.undo
                  : record.verified
                  ? Icons.check_circle_outline
                  : Icons.warning_amber_outlined,
            ),
            title: Text(record.date),
            subtitle: Text(
              [
                source.label,
                if (source.library is OrganizationFolder)
                  record.roots.join(' · '),
                '${record.statusKey.tl} · ${record.done}/${record.total}',
              ].join('\n'),
            ),
            trailing: _loading
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.arrow_right),
            onTap: _loading ? null : () => _open(record),
          );
        },
      );
}

typedef _Detail = ({String path, String? from, bool directory});

class _RecordPage extends StatefulWidget {
  const _RecordPage({required this.item, required this.record});

  final _LogFile item;
  final OrganizationRecord record;

  @override
  State<_RecordPage> createState() => _RecordPageState();
}

class _RecordPageState extends State<_RecordPage> {
  OrganizationRecord get _record => widget.record;
  _Source get _source => widget.item.source;
  late final _blocked = _record.blockedReason(_source.library);
  late final _details = <_Detail>[
    for (final path in _record.directories)
      (path: path, from: null, directory: true),
    for (final change in _record.changes.entries)
      (path: change.key, from: change.value, directory: false),
  ];
  late List<_Detail> _visible = _details;
  bool _checkOnly = false;
  final _search = TextEditingController();
  String _query = '';
  String? _progress;
  String? _message;
  CancelToken? _scan;
  bool _reload = false;
  bool _changed = false;

  @override
  void dispose() {
    _search.dispose();
    _scan?.cancel();
    super.dispose();
  }

  bool _needsCheck(_Detail row) =>
      !_confirmed(row) ||
      _record.undoUncertain ||
      !_record.verified && _record.done.length == _record.changes.length;

  bool _confirmed(_Detail row) =>
      row.directory || _record.done.contains(row.path);

  void _filter() => setState(() {
    _visible = _query.isEmpty && !_checkOnly
        ? _details
        : _details.where((row) {
            if (_checkOnly && !_needsCheck(row)) return false;
            return _query.isEmpty ||
                row.path.toLowerCase().contains(_query) ||
                row.from?.toLowerCase().contains(_query) == true;
          }).toList();
  });

  void _update(String message) {
    if (mounted) setState(() => _progress = message);
  }

  Future<void> _mark(String state) async {
    await widget.item.file.writeAsString(
      '${jsonEncode({'undoState': state})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<void> _reverse() async {
    if (_progress != null || _reload) return;
    final blocked = _record.blockedReason(_source.library);
    if (blocked != null) {
      setState(() => _message = blocked);
      return;
    }
    FocusScope.of(context).unfocus();
    final token = _scan = CancelToken();
    final record = _record;
    final library = _source.library;
    OrganizationSession? session;
    var marked = false;
    var success = false;
    _message = null;
    _update('Checking file versions…'.tl);
    try {
      session = OrganizationSession(
        library is OrganizationFolder
            ? OrganizationFolder(
                accountId: library.accountId,
                name: library.name,
                directory: record.roots.single,
              )
            : library,
      );
      final files = await session.scan(
        record.roots,
        cancelToken: token,
        onProgress: (count) =>
            _update('Scanning folders… @count'.tlParams({'count': count})),
      );
      if (!mounted || token.isCancelled) return;
      final lookup = {for (final file in files) file.path: file};
      final changes = <OrganizationChange>[];
      _update('Checking file versions…'.tl);
      final caps = await session.capabilities();
      if (!mounted || token.isCancelled) return;
      for (final entry in record.changes.entries) {
        final file = lookup[entry.key];
        if (file == null ||
            !caps.move ||
            !session.canMove(file) ||
            OrganizationLog.fileVersion(file) != record.versions[entry.key]) {
          throw StateError(
            'Cannot undo. File changed or unavailable: @path'.tlParams({
              'path': entry.key,
            }),
          );
        }
        changes.add(
          OrganizationChange(
            groupId: 'undo',
            source: file,
            destination: entry.value!,
          ),
        );
      }
      _update('Simulating library scan…'.tl);
      final preview = await session.preview(changes);
      if (!mounted || token.isCancelled) return;
      setState(() {
        _scan = null;
        _progress = null;
      });
      var confirmed = false;
      await showConfirmDialog(
        context: context,
        title: 'Undo file moves?'.tl,
        content: [
          _source.label,
          record.roots.join('\n'),
          preview,
          'Only files with matching versions will be moved back. Empty folders are kept.'
              .tl,
        ].join('\n\n'),
        confirmText: 'Undo',
        onConfirm: () => confirmed = true,
      );
      if (!confirmed || !mounted) return;
      final reason = record.blockedReason(library);
      if (reason != null) throw StateError(reason);
      _update('Applying changes…'.tl);
      // 确认后先持久化标记。若进程被终止，原批次不会再显示为可撤销。
      _reload = true;
      final stat = await widget.item.file.stat();
      if (stat.size != record.length || stat.modified != record.modified) {
        throw StateError('The log changed. Reopen the record.'.tl);
      }
      if (!mounted) return;
      await _mark('pending');
      marked = true;
      if (!mounted) return;
      _message = await session.execute(
        changes,
        onProgress: (done) => _update(
          'Applying changes… @done/@total'.tlParams({
            'done': done,
            'total': changes.length,
          }),
        ),
      );
      success = true;
    } catch (error) {
      if (!token.isCancelled) {
        _message = switch (error) {
          StateError() => error.message,
          FormatException() => error.message,
          RemoteStorageException() => error.message,
          _ => 'Unable to complete the operation. Please try again.'.tl,
        };
      }
    } finally {
      if (marked && session != null) {
        _changed = success || session.needsRescan;
        final state = success
            ? 'done'
            : _changed
            ? 'stopped'
            : 'canceled';
        record.undoState = state == 'canceled' ? null : state;
        try {
          await _mark(state);
        } on FileSystemException {
          record.undoState = 'pending';
          _message = 'Undo interrupted. Check the undo batch.'.tl;
        }
        if (_changed && !success) {
          _message = {
            'Undo interrupted. Check the undo batch.'.tl,
            ?_message,
          }.join('\n');
        }
      }
      session?.dispose();
      if (mounted) {
        _progress = null;
        _scan = null;
        _filter();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final record = _record;
    final busy = _progress != null;
    return PopScope<bool>(
      canPop: !busy && !_reload,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !busy && _reload) context.pop(_changed);
      },
      child: Scaffold(
        appBar: Appbar(title: Text(record.date)),
        body: SafeArea(
          child: PageContent(
            maxWidth: 900,
            child: ListView.builder(
              padding: const EdgeInsets.only(bottom: 16),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              itemCount: _visible.isEmpty ? 2 : _visible.length + 1,
              itemBuilder: (context, index) {
                if (index == 0) return ModernPanel(child: _header(context));
                if (_visible.isEmpty) {
                  return ListTile(title: Text('No matching operations'.tl));
                }
                final row = _visible[index - 1];
                final check = _needsCheck(row);
                final status = !_confirmed(row)
                    ? 'Unconfirmed'.tl
                    : check
                    ? 'Confirmed. Check the current file.'.tl
                    : record.undoState == 'done' && !row.directory
                    ? 'Undone'.tl
                    : record.verified
                    ? 'Verified'.tl
                    : 'Confirmed'.tl;
                return PanelListItem(
                  index: index - 1,
                  count: _visible.length,
                  child: ListTile(
                    leading: Icon(
                      check
                          ? Icons.warning_amber_outlined
                          : row.directory
                          ? Icons.create_new_folder_outlined
                          : Icons.check_circle_outline,
                    ),
                    title: Text(
                      [
                        if (row.directory)
                          'Created folder'.tl
                        else if (row.from == null)
                          'Create metadata'.tl
                        else
                          'Move file'.tl,
                        status,
                      ].join(' · '),
                    ),
                    subtitle: SelectableText(
                      [
                        if (row.from case final from?)
                          'Original path: @path'.tlParams({'path': from}),
                        'Target path: @path'.tlParams({'path': row.path}),
                      ].join('\n'),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context) {
    final record = _record;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_source.label, style: Theme.of(context).textTheme.titleMedium),
          SelectableText(record.roots.join('\n')),
          const SizedBox(height: 8),
          Text(
            '${record.status} · ${record.done.length}/${record.changes.length}',
          ),
          if (record.metadataStage case final stage?)
            Text(
              stage.message.tl,
              style: TextStyle(color: context.colorScheme.error),
            ),
          if (record.intermediate case final location?)
            SelectableText(
              'Check this intermediate path: @path'.tlParams({
                'path': location,
              }),
              style: TextStyle(color: context.colorScheme.error),
            ),
          if (_blocked case final reason? when reason != record.status)
            Text(reason),
          if (_message != null) SelectableText(_message!),
          if (_progress != null) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
            Text(_progress!),
            if (_scan != null)
              TextButton(
                onPressed: () => _scan?.cancel(),
                child: Text('Cancel'.tl),
              ),
          ] else if (_blocked == null && !_reload)
            TextButton.icon(
              onPressed: _reverse,
              icon: const Icon(Icons.undo),
              label: Text('Undo file moves'.tl),
            ),
          const SizedBox(height: 12),
          TextField(
            controller: _search,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search),
              labelText: 'Search paths'.tl,
            ),
            onChanged: (value) {
              _query = value.trim().toLowerCase();
              _filter();
            },
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('Only show items to check'.tl),
            value: _checkOnly,
            onChanged: (value) {
              _checkOnly = value == true;
              _filter();
            },
          ),
        ],
      ),
    );
  }
}
