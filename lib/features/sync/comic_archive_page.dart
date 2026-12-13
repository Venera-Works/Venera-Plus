import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/sync/comic_backup.dart';
import 'comic_archive_transfer_dialog.dart';
import 'package:venera_plus/foundation/appdata.dart';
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
      if (_target != target) files = [];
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
    return Scaffold(
      appBar: Appbar(
        title: Text("Comic Archive".tl),
        actions: [
          IconButton(
            tooltip: "Refresh".tl,
            onPressed: _refreshAction,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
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
          Expanded(child: buildBody()),
          if (selected.isNotEmpty) buildActions(),
        ],
      ),
    );
  }

  VoidCallback? get _refreshAction => isLoading || isWorking ? null : refresh;

  Widget buildBody() {
    if (isLoading) {
      return const ListLoadingIndicator().toCenter();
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
    return ListView.builder(
      itemCount: files.length,
      itemBuilder: (context, index) {
        final file = files[index];
        return CheckboxListTile(
          value: selected.contains(file),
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
      },
    );
  }

  Widget buildActions() {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: isWorking ? null : restoreSelected,
                icon: const Icon(Icons.download),
                label: Text("Download and Import".tl),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: isWorking ? null : deleteSelected,
                icon: const Icon(Icons.delete_outline),
                label: Text("Delete".tl),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> restoreSelected() async {
    final target = _target;
    final refreshId = _refreshId;
    if (!_isCurrent(refreshId, target)) {
      _onTargetChanged();
      return;
    }
    final targets = selected.toList();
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
    final target = _target;
    final refreshId = _refreshId;
    if (!_isCurrent(refreshId, target)) {
      _onTargetChanged();
      return;
    }
    final targets = selected.toList();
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
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text("Confirm".tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !_isCurrent(refreshId, target)) return;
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
