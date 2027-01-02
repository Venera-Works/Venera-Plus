import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/sync/comic_backup.dart';
import 'comic_archive_transfer_dialog.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

class ComicArchivePage extends StatefulWidget {
  const ComicArchivePage({super.key});

  @override
  State<ComicArchivePage> createState() => _ComicArchivePageState();
}

class _ComicArchivePageState extends State<ComicArchivePage> {
  List<BackupFile> files = [];
  final selected = <BackupFile>{};
  final _search = TextEditingController();
  final _searchKey = GlobalKey();
  final _scroll = ScrollController(keepScrollOffset: false);
  String _query = '';

  List<BackupFile> get _visibleFiles => _query.isEmpty
      ? files
      : files
            .where((file) => file.name.toLowerCase().contains(_query))
            .toList();

  void _filter(String text) {
    if (isWorking || isLoading) return;
    setState(() {
      _query = text.trim().toLowerCase();
      selected.removeWhere((file) => !file.name.toLowerCase().contains(_query));
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  bool isLoading = true;
  bool isWorking = false;
  String? error;
  String? _target;
  int _refreshId = 0;

  @override
  void initState() {
    super.initState();
    appdata.settings.addListener(_onTargetChanged);
    ComicBackupManager.archiveTaskChanges.addListener(_onTargetChanged);
    RemoteStorageAccounts.instance.openListBindingChanges.addListener(
      _onTargetChanged,
    );
    refresh(useCache: true);
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    appdata.settings.removeListener(_onTargetChanged);
    ComicBackupManager.archiveTaskChanges.removeListener(_onTargetChanged);
    RemoteStorageAccounts.instance.openListBindingChanges.removeListener(
      _onTargetChanged,
    );
    super.dispose();
  }

  void _onTargetChanged() {
    if (_target != ComicBackupManager.archiveListTarget) {
      refresh(useCache: true);
    }
  }

  bool _isCurrent(int refreshId, String? target) =>
      refreshId == _refreshId && target == ComicBackupManager.archiveListTarget;

  Future<void> refresh({bool useCache = false}) async {
    final target = ComicBackupManager.archiveListTarget;
    final id = ++_refreshId;
    setState(() {
      if (_target != target) {
        files = [];
        _search.clear();
        _query = '';
      }
      _target = target;
      isLoading = true;
      error = null;
      selected.clear();
    });
    // 同一次设置保存可能连续更新账户和目录，等它写完再开始读取。
    await Future<void>.value();
    if (!mounted ||
        id != _refreshId ||
        ComicBackupManager.archiveTargetChanging) {
      return;
    }
    final result = await ComicBackupManager.listBackupsForPage(
      refresh: !useCache,
    );
    if (!mounted || id != _refreshId) return;
    if (target != ComicBackupManager.archiveListTarget) {
      _onTargetChanged();
      return;
    }
    setState(() {
      isLoading = false;
      if (result.error) {
        error = result.errorMessage;
      } else {
        files = result.data;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    return Scaffold(
      appBar: Appbar(
        title: Text("Comic Archive".tl),
        actions: [
          if (modern != null && files.isNotEmpty && !isLoading && error == null)
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: context.width * 0.25),
              child: Text(
                '@count files'.tlParams({'count': files.length}),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          IconButton(
            tooltip: "Refresh".tl,
            onPressed: _refreshAction,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: modern == null ? double.infinity : 760,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scale = MediaQuery.textScalerOf(context).scale(16) / 16;
              final compact =
                  constraints.maxHeight <
                      (modern == null ? 320 : 380) * scale ||
                  scale > 1.4 ||
                  error != null;
              final actionItems = [
                if (selected.isNotEmpty) ...[
                  Text(
                    'Selected @count archives'.tlParams({
                      'count': selected.length,
                    }),
                    textAlign: TextAlign.center,
                    style: modern == null
                        ? null
                        : Theme.of(context).textTheme.titleSmall,
                  ),
                  buildActions(),
                ],
              ];
              final actions = modern == null || actionItems.isEmpty
                  ? actionItems
                  : [
                      Card(
                        margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                        child: Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Column(children: actionItems),
                        ),
                      ),
                    ];
              final header = [
                if (files.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: TextField(
                      key: _searchKey,
                      controller: _search,
                      enabled: !isWorking && !isLoading,
                      onChanged: _filter,
                      onSubmitted: (_) => FocusScope.of(context).unfocus(),
                      onTapOutside: (_) => FocusScope.of(context).unfocus(),
                      textInputAction: TextInputAction.search,
                      decoration: InputDecoration(
                        hintText: 'Search archive filenames'.tl,
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _search.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear'.tl,
                                icon: const Icon(Icons.clear),
                                onPressed: isWorking || isLoading
                                    ? null
                                    : () {
                                        _search.clear();
                                        _filter('');
                                      },
                              ),
                      ),
                    ),
                  ),
                if (error != null && files.isNotEmpty)
                  MaterialBanner(
                    content: Text(error!.tl),
                    actions: [
                      TextButton(
                        onPressed: _refreshAction,
                        child: Text('Refresh list'.tl),
                      ),
                    ],
                  ),
              ];
              // 键盘或大字号压缩高度时，把搜索、操作和结果放进同一个可拖动的视口。
              return Column(
                children: [
                  if (!compact) ...header,
                  Expanded(
                    child: buildBody(
                      compact ? [...header, ...actions] : const [],
                    ),
                  ),
                  if (!compact) ...actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  VoidCallback? get _refreshAction => isLoading || isWorking ? null : refresh;

  Widget _emptyState() {
    if (isLoading) {
      return const ListLoadingIndicator().toCenter();
    }
    if (context.modernTheme != null) {
      final colors = context.colorScheme;
      final failed = error != null && files.isEmpty;
      final filtered = files.isNotEmpty;
      final config = BackupConfig.fromSettings();
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircleAvatar(
                radius: 32,
                backgroundColor: failed
                    ? colors.errorContainer
                    : colors.primaryContainer,
                foregroundColor: failed
                    ? colors.onErrorContainer
                    : colors.onPrimaryContainer,
                child: Icon(
                  failed
                      ? Icons.cloud_off_outlined
                      : filtered
                      ? Icons.search_off_rounded
                      : Icons.inventory_2_outlined,
                  size: 30,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                failed
                    ? error!.tl
                    : filtered
                    ? 'No matching archives'.tl
                    : 'No archive files'.tl,
                textAlign: TextAlign.center,
                style: failed
                    ? Theme.of(context).textTheme.bodyLarge
                    : Theme.of(context).textTheme.titleMedium,
              ),
              if (!filtered && !failed && config.isValid) ...[
                const SizedBox(height: 6),
                Text(
                  config.location?.directory ?? config.remotePath,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
              if (!filtered) ...[
                const SizedBox(height: 16),
                FilledButton.tonalIcon(
                  onPressed: _refreshAction,
                  icon: const Icon(Icons.refresh),
                  label: Text(failed ? 'Retry'.tl : 'Refresh list'.tl),
                ),
              ],
            ],
          ),
        ),
      );
    }
    if (error != null && files.isEmpty) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(error!.tl, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          FilledButton(onPressed: _refreshAction, child: Text("Retry".tl)),
        ],
      ).paddingHorizontal(16);
    }
    if (files.isEmpty) {
      return Center(child: Text("No archive files".tl));
    }
    return Center(child: Text('No matching archives'.tl));
  }

  Widget buildBody(List<Widget> header) {
    final visible = _visibleFiles;
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    return Scrollbar(
      controller: _scroll,
      interactive: true,
      thumbVisibility: true,
      thickness: App.isDesktop ? 8 : 12,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: CustomScrollView(
          controller: _scroll,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            if (header.isNotEmpty)
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: header,
                ),
              ),
            if (isLoading || visible.isEmpty)
              SliverFillRemaining(hasScrollBody: false, child: _emptyState())
            else
              SliverPadding(
                padding: modern == null
                    ? const EdgeInsetsDirectional.only(end: 12)
                    : EdgeInsets.fromLTRB(
                        16,
                        4,
                        16,
                        12 + context.padding.bottom,
                      ),
                sliver: SliverList.builder(
                  itemCount: visible.length,
                  itemBuilder: (context, index) {
                    final file = visible[index];
                    final checked = selected.contains(file);
                    final tile = CheckboxListTile(
                      key: ObjectKey(file),
                      value: checked,
                      selected: modern != null && checked,
                      onChanged: isWorking || error != null
                          ? null
                          : (value) {
                              setState(() {
                                if (value == true) {
                                  selected.add(file);
                                } else {
                                  selected.remove(file);
                                }
                              });
                            },
                      title: Text(file.name),
                      subtitle: Text(
                        '${bytesToReadableString(file.size)} · ${_formatTime(file.modified)}',
                      ),
                    );
                    if (modern == null) return tile;
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      clipBehavior: Clip.antiAlias,
                      color: checked
                          ? colors.primaryContainer
                          : colors.surfaceContainerLow,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          modern.controlRadius,
                        ),
                        side: BorderSide(
                          color: checked
                              ? colors.primary
                              : colors.outlineVariant.withValues(alpha: 0.6),
                        ),
                      ),
                      child: tile,
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget buildActions() {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: OverflowBar(
          alignment: MainAxisAlignment.center,
          overflowAlignment: OverflowBarAlignment.center,
          spacing: 12,
          overflowSpacing: 8,
          children: [
            FilledButton.icon(
              onPressed: isWorking ? null : restoreSelected,
              icon: const Icon(Icons.download),
              label: Text("Download and Import".tl),
            ),
            OutlinedButton.icon(
              style: context.modernTheme == null
                  ? null
                  : OutlinedButton.styleFrom(
                      foregroundColor: context.colorScheme.error,
                    ).copyWith(
                      overlayColor: context.modernTheme?.buttonOverlay,
                    ),
              onPressed: isWorking ? null : deleteSelected,
              icon: const Icon(Icons.delete_outline),
              label: Text("Delete".tl),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> restoreSelected() async {
    if (isWorking || isLoading || error != null) return;
    final target = _target;
    final refreshId = _refreshId;
    if (!_isCurrent(refreshId, target)) {
      _onTargetChanged();
      return;
    }
    final targets = _visibleFiles.where(selected.contains).toList();
    if (targets.isEmpty) return;
    setState(() => isWorking = true);
    final BackupResult result;
    try {
      result = await showComicArchiveTransferDialog(
        context,
        title: "Download and Import".tl,
        batch: ComicBackupManager.createRestoreBatch(targets),
      );
    } finally {
      if (mounted) setState(() => isWorking = false);
    }
    if (!mounted || !_isCurrent(refreshId, target)) return;
    setState(() {
      selected.clear();
      if (result.archiveListOutdated) error = 'Remote original file changed';
    });
    context.showMessage(
      message: 'Success: @a, Failed: @b'.tlParams({
        'a': result.success,
        'b': result.failed,
      }),
    );
  }

  Future<void> deleteSelected() async {
    if (isWorking || isLoading || error != null) return;
    final target = _target;
    final refreshId = _refreshId;
    if (!_isCurrent(refreshId, target)) {
      _onTargetChanged();
      return;
    }
    final targets = _visibleFiles.where(selected.contains).toList();
    if (targets.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => ContentDialog(
        title: "Delete".tl,
        content: Text(
          "Delete the selected archives and their metadata and covers?".tl,
        ).paddingHorizontal(16),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text("Cancel".tl),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.colorScheme.error,
              foregroundColor: context.colorScheme.onError,
            ).copyWith(overlayColor: context.modernTheme?.buttonOverlay),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text("Confirm".tl),
          ),
        ],
      ),
    );
    if (confirmed != true ||
        !mounted ||
        !_isCurrent(refreshId, target) ||
        isWorking ||
        isLoading ||
        error != null ||
        !selected.containsAll(targets)) {
      return;
    }
    setState(() => isWorking = true);
    var cancelled = false;
    var deleted = 0;
    var failed = 0;
    var currentTitle = '';
    final controller = showLoadingDialog(
      context,
      message: 'Delete'.tl,
      withProgress: true,
      barrierDismissible: false,
      closeOnCancel: false,
      onCancel: () => cancelled = true,
      progressDetails: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text("${deleted + failed} / ${targets.length}"),
          const SizedBox(height: 8),
          Text(currentTitle, overflow: TextOverflow.ellipsis),
        ],
      ),
    );
    try {
      for (final file in targets) {
        if (cancelled || !_isCurrent(refreshId, target)) break;
        currentTitle = file.name;
        controller.setProgress((deleted + failed) / targets.length);
        try {
          final result = await ComicBackupManager.deleteBackup(file);
          if (result.error) {
            failed++;
          } else {
            deleted++;
          }
        } catch (error, stack) {
          failed++;
          Log.error('Delete archive file', error, stack);
        }
      }
    } finally {
      controller.close();
      if (mounted) setState(() => isWorking = false);
    }
    if (!mounted || !_isCurrent(refreshId, target)) return;
    context.showMessage(
      message: 'Deleted: @a, Failed: @b, Not started: @c'.tlParams({
        'a': deleted,
        'b': failed,
        'c': targets.length - deleted - failed,
      }),
    );
    await refresh();
  }

  static String _formatTime(DateTime time) {
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    return '${time.year}-${twoDigits(time.month)}-${twoDigits(time.day)} '
        '${twoDigits(time.hour)}:${twoDigits(time.minute)}';
  }
}
