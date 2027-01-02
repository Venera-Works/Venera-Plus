import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

/// 自定义加载器按原样返回已校验的目录路径，目录路径必须以斜杠结尾。
typedef RemoteDirectoryLoader =
    Future<List<RemoteEntry>> Function(RemoteFileStore store, String directory);

/// Browser shared by library (multi-select) and single-target sync/backup UI.
class RemoteDirectoryPicker extends StatefulWidget {
  const RemoteDirectoryPicker({
    super.key,
    required this.store,
    this.initialDirectories = const [],
    this.multiSelect = false,
    this.loadDirectories,
    this.disposeStore = false,
    this.onDisposeStore,
  });
  final RemoteFileStore store;
  final List<String> initialDirectories;
  final bool multiSelect;
  final RemoteDirectoryLoader? loadDirectories;
  final bool disposeStore;
  final void Function(RemoteFileStore store)? onDisposeStore;
  @override
  State<RemoteDirectoryPicker> createState() => _RemoteDirectoryPickerState();
}

class _RemoteDirectoryPickerState extends State<RemoteDirectoryPicker> {
  var _directory = '/';
  late final List<String> _selected = widget.loadDirectories == null
      ? normalizeRemoteDirectories(
          widget.multiSelect
              ? widget.initialDirectories
              : widget.initialDirectories.take(1),
        )
      : [];
  late Future<List<RemoteEntry>> _entries;
  bool _loaded = false;
  bool get _canSelect => widget.loadDirectories == null || _loaded;

  @override
  void initState() {
    super.initState();
    if (widget.loadDirectories != null) {
      // 重新选择时必须重新确认原目录仍在列表中，不能直接沿用旧选择。
      final saved = widget.initialDirectories.firstOrNull;
      if (saved != null &&
          saved.length > 1 &&
          saved.startsWith('/') &&
          saved.endsWith('/')) {
        _directory = _parentDirectory(saved);
      }
      _entries = _loadDirectories(_directory, saved: saved);
      return;
    }
    final saved = widget.multiSelect ? null : _selected.firstOrNull;
    if (saved != null && saved != '/') {
      _directory = _parentDirectory(saved);
      if (_directory != '/') {
        _entries = _listSavedDirectoryParent(saved);
        return;
      }
    }
    _entries = widget.store.list(_directory);
  }

  String _parentDirectory(String path) =>
      path.substring(0, path.lastIndexOf('/', path.length - 2) + 1);

  Future<List<RemoteEntry>> _listSavedDirectoryParent(String saved) async {
    try {
      final entries = await widget.store.list(_directory);
      if (entries.any(
        (entry) =>
            entry.isDirectory && normalizeRemoteDirectory(entry.path) == saved,
      )) {
        return entries;
      }
    } on RemoteStorageException catch (error) {
      if (!error.isNotFound) rethrow;
    }
    if (!mounted) return const [];
    setState(() => _directory = '/');
    return widget.store.list(_directory);
  }

  @override
  void dispose() {
    if (widget.disposeStore) {
      widget.store.cancelAll();
      widget.onDisposeStore?.call(widget.store);
    }
    super.dispose();
  }

  Future<List<RemoteEntry>> _loadDirectories(
    String path, {
    String? saved,
  }) async {
    final entries = await widget.loadDirectories!(widget.store, path);
    if (mounted && _directory == path) {
      setState(() {
        _loaded = true;
        if (saved != null &&
            (saved == path || entries.any((entry) => entry.path == saved))) {
          _selected.add(saved);
        }
      });
    }
    return entries;
  }

  void _open(String path, {bool refresh = false}) => setState(() {
    if (widget.loadDirectories != null) {
      _directory = path;
      _loaded = false;
      _selected.removeWhere((selected) => selected != path);
      _entries = _loadDirectories(path);
      return;
    }
    _directory = normalizeRemoteDirectory(path);
    _entries = widget.store.list(_directory, refresh: refresh);
  });

  void _select(String path) => setState(() {
    if (_selected.contains(path)) {
      _selected.remove(path);
    } else {
      if (!widget.multiSelect) _selected.clear();
      _selected.add(path);
    }
  });

  void _showSelectedDirectories() {
    Widget selection(BuildContext _, [ScrollController? scroll]) =>
        StatefulBuilder(
          builder: (context, setSheetState) => ListView.builder(
            controller: scroll,
            shrinkWrap: scroll == null,
            itemCount: _selected.length,
            itemBuilder: (context, index) {
              final path = _selected[index];
              return ListTile(
                leading: scroll == null
                    ? null
                    : Icon(
                        Icons.folder_outlined,
                        color: context.colorScheme.primary,
                      ),
                title: Text(path),
                trailing: IconButton(
                  tooltip: 'Remove'.tl,
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: () {
                    setState(() => _selected.remove(path));
                    setSheetState(() {});
                    if (_selected.isEmpty) Navigator.pop(context);
                  },
                ),
              );
            },
          ),
        );

    if (context.modernTheme != null) {
      showAdaptivePanel<void>(
        context,
        builder: (panel, scroll) => Column(
          children: [
            ListTile(
              title: Text(
                'Recognition Directories'.tl,
                style: Theme.of(panel).textTheme.titleMedium,
              ),
              trailing: const CloseButton(),
            ),
            Expanded(child: selection(panel, scroll)),
          ],
        ),
      );
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(top: false, child: selection(context)),
    );
  }

  Widget _selectionSummary() {
    final count = Text(
      '@count folders selected'.tlParams({'count': _selected.length}),
    );
    if (!widget.multiSelect || _selected.isEmpty) return count;
    return TextButton.icon(
      style: actionButtonStyle.copyWith(
        alignment: AlignmentDirectional.centerStart,
      ),
      onPressed: _showSelectedDirectories,
      label: count,
      icon: const Icon(Icons.expand_less),
      iconAlignment: IconAlignment.end,
    );
  }

  Widget _folderTile(String path, String name, {bool current = false}) {
    final normalizedPath = widget.loadDirectories == null
        ? normalizeRemoteDirectory(path)
        : path;
    final selected = _selected.contains(normalizedPath);
    final modern = context.modernTheme != null;
    final colors = context.colorScheme;
    return ListTile(
      leading: Icon(
        current ? Icons.folder_open : Icons.folder_outlined,
        color: modern ? colors.primary : null,
      ),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: current
          ? Text(normalizedPath == '/' ? 'Root directory'.tl : normalizedPath)
          : null,
      enabled: _canSelect,
      selected: selected,
      selectedTileColor: modern
          ? colors.primaryContainer
          : colors.primaryContainer.withValues(alpha: 0.35),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!current) Icon(modern ? Icons.arrow_right : Icons.chevron_right),
          Checkbox(
            value: selected,
            onChanged: _canSelect ? (_) => _select(normalizedPath) : null,
          ),
        ],
      ),
      onTap: current
          ? () => _select(normalizedPath)
          : () => _open(normalizedPath),
    );
  }

  Widget _folderState({
    required IconData icon,
    required Color color,
    required String message,
    VoidCallback? retry,
  }) => SliverFillRemaining(
    hasScrollBody: false,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (context.modernTheme != null)
              CircleAvatar(
                radius: 30,
                backgroundColor: color.withValues(alpha: .1),
                child: Icon(icon, color: color, size: 30),
              )
            else
              Icon(icon, color: color, size: 36),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: color),
            ),
            if (retry != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                style: actionButtonStyle,
                onPressed: retry,
                icon: const Icon(Icons.refresh),
                label: Text('Retry'.tl),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (modern == null) ...[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Text(
              'Current path: @path'.tlParams({'path': _directory}),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          const Divider(height: 1),
          _folderTile(_directory, 'Current folder'.tl, current: true),
          const Divider(height: 1),
        ],
        Expanded(
          child: FutureBuilder<List<RemoteEntry>>(
            future: _entries,
            builder: (context, snapshot) {
              final loading = snapshot.connectionState != ConnectionState.done;
              if (modern == null && loading) {
                return const Center(child: CircularProgressIndicator());
              }
              final directories =
                  snapshot.data?.where((entry) => entry.isDirectory).toList() ??
                  const <RemoteEntry>[];
              return CustomScrollView(
                key: modern == null ? null : ValueKey(_directory),
                slivers: [
                  if (modern != null)
                    SliverToBoxAdapter(
                      child: Card(
                        margin: const EdgeInsets.only(bottom: 12),
                        clipBehavior: Clip.antiAlias,
                        child: _folderTile(
                          _directory,
                          'Current folder'.tl,
                          current: true,
                        ),
                      ),
                    ),
                  if (_directory != '/' && !loading)
                    SliverToBoxAdapter(
                      child: ListTile(
                        leading: Icon(
                          Icons.arrow_upward,
                          color: modern == null ? null : colors.primary,
                        ),
                        title: Text('Parent directory'.tl),
                        onTap: () => _open(_parentDirectory(_directory)),
                      ),
                    ),
                  if (loading)
                    const SliverFillRemaining(
                      hasScrollBody: false,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  else if (snapshot.hasError)
                    _folderState(
                      icon: Icons.error_outline,
                      color: colors.error,
                      message: '${snapshot.error}',
                      retry: () => _open(_directory, refresh: true),
                    )
                  else if (directories.isEmpty)
                    _folderState(
                      icon: Icons.folder_outlined,
                      color: colors.onSurfaceVariant,
                      message: 'No subfolders'.tl,
                    )
                  else
                    SliverList.builder(
                      itemCount: directories.length,
                      itemBuilder: (context, index) {
                        final entry = directories[index];
                        final tile = _folderTile(entry.path, entry.name);
                        if (modern == null) return tile;
                        return Material(
                          color: colors.surfaceContainerLow,
                          borderRadius: BorderRadius.vertical(
                            top: index == 0
                                ? Radius.circular(modern.panelRadius)
                                : Radius.zero,
                            bottom: index == directories.length - 1
                                ? Radius.circular(modern.panelRadius)
                                : Radius.zero,
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: tile,
                        );
                      },
                    ),
                ],
              );
            },
          ),
        ),
        const Divider(height: 1),
        Padding(
          padding: modern == null
              ? const EdgeInsets.all(16)
              : const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              Expanded(child: _selectionSummary()),
              const SizedBox(width: 16),
              FilledButton(
                style: modern == null ? actionButtonStyle : null,
                onPressed:
                    !_canSelect || !widget.multiSelect && _selected.isEmpty
                    ? null
                    : () => Navigator.pop(context, List<String>.of(_selected)),
                child: Text('Done'.tl),
              ),
            ],
          ),
        ),
      ],
    );
    return Scaffold(
      appBar: Appbar(title: Text('Select Remote Directory'.tl)),
      body: SafeArea(
        child: modern == null
            ? body
            : Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 760),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: body,
                  ),
                ),
              ),
      ),
    );
  }
}
