import 'dart:async';
import 'package:venera_plus/foundation/image_enhancement/cache.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/local_storage_guard.dart';
import 'package:venera_plus/features/local_comics/local_storage_migration.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

import 'setting_components.dart';

Future<List<Object>> clearStorageCaches(
  Future<void> Function() enhancement,
  Future<void> Function() original,
) async {
  final errors = <Object>[];
  for (final clear in [enhancement, original]) {
    try {
      await clear();
    } catch (error, stack) {
      Log.error('Clear cache', error, stack);
      errors.add(error);
    }
  }
  return errors;
}

class EnhancementCacheLimitSetting extends StatelessWidget {
  const EnhancementCacheLimitSetting({super.key, required this.onChanged});
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) => CallbackSetting(
    title: 'Image enhancement cache limit'.tl,
    subtitle: "${appdata.settings['srCacheMiB']} MiB",
    actionTitle: 'Set'.tl,
    callback: () => showInputDialog(
      context: context,
      title: 'Image enhancement cache limit'.tl,
      hintText: '1–16384 MiB',
      inputValidator: RegExp(r'^\d+$'),
      onConfirm: (value) {
        final limit = int.tryParse(value);
        if (limit == null || limit < 1 || limit > 16384) {
          return '1–16384 MiB';
        }
        appdata.settings['srCacheMiB'] = limit;
        appdata.saveData();
        if (context.mounted) onChanged();
        return null;
      },
    ),
  );
}

class StorageSettings extends StatefulWidget {
  const StorageSettings({super.key});

  @override
  State<StorageSettings> createState() => _StorageSettingsState();
}

class _StorageSettingsState extends State<StorageSettings> {
  bool _changingStoragePath = false;
  VoidCallback? _disposeStorageDialog;

  @override
  void dispose() {
    final disposeDialog = _disposeStorageDialog;
    if (disposeDialog != null) scheduleMicrotask(disposeDialog);
    super.dispose();
  }

  Future<void> _changeStoragePath() async {
    if (_changingStoragePath || LocalManager().storageCleanup != null) return;
    setState(() => _changingStoragePath = true);
    VoidCallback? closeProgress;
    LoadingDialogController? rebindLoading;
    String? error;
    var rebindDeclined = false;
    var migrationCancelled = false;
    try {
      final String? path;
      if (App.isAndroid) {
        path = (await DirectoryPicker().pickDirectory())?.path;
      } else if (App.isIOS) {
        path = await selectDirectoryIOS();
      } else {
        path = await selectDirectory();
      }
      if (path == null || !mounted) return;

      final cancellation = LocalStorageMigrationCancellation();
      final status =
          ValueNotifier<
            ({LocalStorageMigrationProgress? progress, bool cancelling})
          >((progress: null, cancelling: false));
      late final DialogRoute<void> route;
      void requestCancel() {
        if (!mounted || !route.isActive || !cancellation.canCancel) return;
        final progress = status.value.progress;
        if (progress == null) return;
        cancellation.cancel();
        status.value = (progress: progress, cancelling: true);
      }

      route = DialogRoute<void>(
        context: context,
        barrierDismissible: false,
        builder: (context) => ValueListenableBuilder(
          valueListenable: status,
          builder: (context, state, _) {
            final progress = state.progress;
            final total = progress?.totalFiles;
            final processed = progress?.processedFiles ?? 0;
            final canCancel = progress != null && cancellation.canCancel;
            final copying =
                progress?.phase == LocalStorageMigrationPhase.copying;
            return ContentDialog(
              title: switch (progress?.phase) {
                null || LocalStorageMigrationPhase.planning =>
                  'Preparing storage migration'.tl,
                LocalStorageMigrationPhase.copying =>
                  'Copying and verifying files'.tl,
                LocalStorageMigrationPhase.committing =>
                  'Finishing storage migration'.tl,
              },
              dismissible: canCancel,
              onClose: requestCancel,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  LinearProgressIndicator(
                    value: copying && total != null && total > 0
                        ? processed / total
                        : null,
                    backgroundColor: context.colorScheme.surfaceContainer,
                  ),
                  if (total != null) ...[
                    const SizedBox(height: 16),
                    Text(
                      '@processed of @total files processed'.tlParams({
                        'processed': processed,
                        'total': total,
                      }),
                    ),
                  ],
                  if (state.cancelling) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Cancellation requested. Waiting for the current operation to finish safely.'
                          .tl,
                    ),
                  ],
                ],
              ).paddingHorizontal(16).paddingVertical(16),
              actions: [
                FilledButton(
                  onPressed: canCancel ? requestCancel : null,
                  child: Text('Cancel'.tl),
                ),
              ],
            );
          },
        ),
      );
      void closeMigrationDialog() {
        if (route.isActive) route.navigator?.removeRoute(route);
      }

      void keepOpenOnBack() {
        // 返回只移除这条内部历史，弹窗保留到操作安全结束。
        route.addLocalHistoryEntry(
          LocalHistoryEntry(
            impliesAppBarDismissal: false,
            onRemove: () {
              keepOpenOnBack();
              scheduleMicrotask(requestCancel);
            },
          ),
        );
      }

      closeProgress = closeMigrationDialog;
      _disposeStorageDialog = () {
        cancellation.cancel();
        closeMigrationDialog();
      };
      unawaited(Navigator.of(context, rootNavigator: true).push(route));
      keepOpenOnBack();
      unawaited(route.completed.then((_) => status.dispose()));

      error = await LocalManager().setNewPath(
        path,
        migrationCancellation: cancellation,
        onMigrationProgress: (progress) {
          if (mounted && route.isActive) {
            status.value = (
              progress: progress,
              cancelling: cancellation.isCancelled,
            );
          }
        },
        onMigrationCancelled: () => migrationCancelled = true,
        confirmRebind: () async {
          closeMigrationDialog();
          _disposeStorageDialog = null;
          if (!mounted) return false;
          var confirmed = false;
          await showConfirmDialog(
            context: context,
            title: 'Change Storage Path'.tl,
            content:
                'The current storage folder is unavailable. Use the selected empty folder for new comics? Existing comics and unfinished downloads will stay linked to the old folder. To move them, cancel and restore access first.'
                    .tl,
            onConfirm: () => confirmed = true,
          );
          rebindDeclined = !confirmed || !mounted;
          if (rebindDeclined) return false;
          final loading = rebindLoading = showLoadingDialog(
            App.rootContext,
            allowCancel: false,
          );
          _disposeStorageDialog = loading.close;
          return true;
        },
      );
    } catch (exception, stack) {
      Log.error('Change storage path', exception, stack);
      error = exception.toString();
    } finally {
      closeProgress?.call();
      rebindLoading?.close();
      _disposeStorageDialog = null;
      if (mounted) setState(() => _changingStoragePath = false);
    }
    if (!mounted || rebindDeclined) return;
    final cleanup = LocalManager().storageCleanup;
    final message = switch ((error, migrationCancelled, cleanup)) {
      (final error?, _, _) => 'Failed to change storage path: @error'.tlParams({
        'error': error,
      }),
      (null, true, _) =>
        'Storage migration cancelled. Your library remains in its original folder. Select the same destination to resume.'
            .tl,
      (null, false, final cleanup?) => _cleanupMessage(cleanup),
      (null, false, null) => 'Path set successfully'.tl,
    };
    context.showMessage(message: message);
  }

  String _cleanupTitle(LocalStorageCleanupStatus cleanup) => cleanup.damaged
      ? 'Damaged migration record. Check both folders before clearing it.'.tl
      : cleanup.rollingBack
      ? 'Restoring the old storage folder'.tl
      : cleanup.pendingPublish
      ? 'Storage switch incomplete. Imports and downloads are paused.'.tl
      : cleanup.published && LocalManager().path == cleanup.destination
      ? 'Storage path changed. Items were kept in the old folder.'.tl
      : 'Storage cleanup requires attention'.tl;

  String _cleanupMessage(LocalStorageCleanupStatus cleanup) =>
      [_cleanupTitle(cleanup), ..._cleanupReasons(cleanup)].join('\n');

  Iterable<String> _cleanupReasons(LocalStorageCleanupStatus cleanup) => cleanup
      .issues
      .entries
      .map((entry) => '${entry.value} · ${_cleanupIssueLabel(entry.key).tl}');

  String _cleanupDetails(LocalStorageCleanupStatus cleanup) => [
    if (cleanup.source.isNotEmpty)
      'Old folder: @path'.tlParams({'path': cleanup.source}),
    if (cleanup.pendingFiles case final count?)
      '@count migrated files still pending'.tlParams({'count': count}),
    ..._cleanupReasons(cleanup),
    if (cleanup.damaged ||
        (cleanup.pendingPublish &&
            !cleanup.canRollback &&
            !cleanup.rollingBack))
      'Automatic recovery is unavailable. Check your files and restore the storage configuration manually.'
          .tl
    else if (cleanup.pendingPublish)
      'New folder: @path'.tlParams({'path': cleanup.destination})
    else
      'Only files that still match the verified copy will be removed on retry or restart.'
          .tl,
  ].join('\n');

  String _cleanupIssueLabel(LocalStorageCleanupIssue issue) => switch (issue) {
    LocalStorageCleanupIssue.publicationFailed =>
      'Could not save the storage switch',
    LocalStorageCleanupIssue.queueIncomplete =>
      'Restore the missing download sources and retry. The original queue was kept.',
    LocalStorageCleanupIssue.rollbackUnsafe =>
      'The old library could not be verified. Restore missing files and check comic and download paths.',
    LocalStorageCleanupIssue.legacy =>
      'Older migration record. Check the old folder manually.',
    LocalStorageCleanupIssue.invalidRecord => 'Invalid migration record',
    LocalStorageCleanupIssue.unsafePath =>
      'Path or file identity could not be verified',
    LocalStorageCleanupIssue.sourceUnavailable =>
      'Source missing or unreadable',
    LocalStorageCleanupIssue.sourceChanged => 'Source file changed',
    LocalStorageCleanupIssue.targetUnavailable =>
      'Destination missing or unreadable',
    LocalStorageCleanupIssue.targetChanged => 'Destination file changed',
    LocalStorageCleanupIssue.unlistedEntry =>
      'Items outside the migration manifest',
    LocalStorageCleanupIssue.fileDeleteFailed =>
      'Could not delete the source file',
    LocalStorageCleanupIssue.interruptedDeletion =>
      'Deletion interrupted. Check the remaining file manually.',
    LocalStorageCleanupIssue.referenced =>
      'Still used by a comic or unfinished download',
    LocalStorageCleanupIssue.directoryDeleteFailed =>
      'Check empty folders that could not be removed',
    LocalStorageCleanupIssue.cleanupFailed => 'Safe cleanup could not finish',
  };

  Future<void> _resolveCleanup({
    required bool ignore,
    bool rollback = false,
  }) async {
    final manager = LocalManager();
    final before = manager.storageCleanup;
    if (_changingStoragePath || manager.storageOperation || before == null) {
      return;
    }
    setState(() => _changingStoragePath = true);
    try {
      if (ignore || rollback) {
        var confirmed = false;
        await showConfirmDialog(
          context: context,
          title: before.damaged
              ? 'Clear damaged record'.tl
              : rollback
              ? 'Restore the old storage folder'.tl
              : 'Ignore cleanup record'.tl,
          content: before.damaged
              ? 'Clear the damaged migration record and unlock storage? No files will be deleted.'
                    .tl
              : rollback
              ? 'Restore comic and download paths to @path? Files in both folders will be kept.'
                    .tlParams({'path': before.source})
              : 'Clear the migration record and keep the remaining files for manual review?'
                    .tl,
          onConfirm: () => confirmed = true,
        );
        if (!mounted || !confirmed || manager.storageCleanup != before) return;
      }
      await manager.resolveStorageCleanup(ignore: ignore, rollback: rollback);
      if (!mounted) return;
      final cleanup = manager.storageCleanup;
      context.showMessage(
        message: switch ((ignore, cleanup)) {
          (true, _) => 'Cleanup record cleared. Remaining files were kept.'.tl,
          (false, final cleanup?) => _cleanupMessage(cleanup),
          (false, null) when rollback || before.rollingBack =>
            'Restored the old storage path. No files were deleted.'.tl,
          (false, null) => 'Storage cleanup completed'.tl,
        },
      );
    } catch (error, stack) {
      Log.error('Local storage cleanup', error, stack);
      if (mounted) {
        context.showMessage(
          message: error is LocalComicStorageBusy
              ? error.message.tl
              : error.toString(),
        );
      }
    } finally {
      if (mounted) setState(() => _changingStoragePath = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalManager();
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Storage'.tl)),
        SettingPartTitle(title: 'Local Comics'.tl, icon: Icons.folder_outlined),
        ListenableBuilder(
          listenable: manager,
          builder: (_, _) {
            final cleanup = manager.storageCleanup;
            final busy = _changingStoragePath || manager.storageOperation;
            return SliverMainAxisGroup(
              slivers: [
                ListTile(
                  title: Text(SettingEntry.storagePath.title),
                  subtitle: Text(manager.path, softWrap: cleanup != null),
                  trailing: IconButton(
                    tooltip: 'Copy path'.tl,
                    icon: const Icon(Icons.copy),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: manager.path));
                      context.showMessage(
                        message: 'Path copied to clipboard'.tl,
                      );
                    },
                  ),
                ).markSetting(context, SettingEntry.storagePath).toSliver(),
                if (manager.storageNotWritable)
                  ListTile(
                    leading: const Icon(Icons.warning_amber_rounded),
                    title: Text(
                      'Cannot write to the configured storage folder. Check its permissions.'
                          .tl,
                    ),
                  ).toSliver(),
                if (cleanup == null)
                  CallbackSetting(
                        title: SettingEntry.changeStoragePath.title,
                        actionTitle: 'Set'.tl,
                        isLoading: busy,
                        callback: _changeStoragePath,
                      )
                      .markSetting(context, SettingEntry.changeStoragePath)
                      .toSliver()
                else ...[
                  ListTile(
                    title: Text(_cleanupTitle(cleanup)),
                    subtitle: Text(_cleanupDetails(cleanup)),
                  ).toSliver(),
                  CallbackSetting(
                    title: cleanup.pendingPublish
                        ? 'Retry storage switch'.tl
                        : 'Retry safe cleanup'.tl,
                    actionTitle: 'Retry'.tl,
                    isLoading: busy,
                    callback: () => _resolveCleanup(ignore: false),
                  ).toSliver(),
                  if (cleanup.canRollback)
                    CallbackSetting(
                      title: 'Restore the old storage folder'.tl,
                      actionTitle: 'Restore'.tl,
                      isLoading: busy,
                      callback: () =>
                          _resolveCleanup(ignore: false, rollback: true),
                    ).toSliver()
                  else if (!cleanup.pendingPublish)
                    CallbackSetting(
                      title: cleanup.damaged
                          ? 'Clear damaged record'.tl
                          : 'Ignore cleanup record'.tl,
                      actionTitle: 'Ignore'.tl,
                      isLoading: busy,
                      callback: () => _resolveCleanup(ignore: true),
                    ).toSliver(),
                ],
              ],
            );
          },
        ),
        SettingPartTitle(title: 'Downloads'.tl, icon: Icons.download_outlined),
        SliderSetting(
          entry: SettingEntry.downloadThreads,
          settingsIndex: 'downloadThreads',
          interval: 1,
          min: 1,
          max: 16,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.skipUnavailableDownloadImages,
          settingKey: 'skipUnavailableDownloadImages',
        ).toSliver(),
        SettingPartTitle(
          title: 'Cache'.tl,
          icon: Icons.cleaning_services_outlined,
        ),
        ListTile(
          title: Text(SettingEntry.cacheUsage.title),
          subtitle: Text(bytesToReadableString(CacheManager().currentSize)),
        ).markSetting(context, SettingEntry.cacheUsage).toSliver(),
        FutureBuilder<int>(
          future: ImageEnhancementCache.shared.size(trim: true),
          builder: (context, snapshot) => ListTile(
            title: Text('Image enhancement cache'.tl),
            subtitle: Text(
              snapshot.hasData
                  ? bytesToReadableString(snapshot.data!)
                  : snapshot.hasError
                  ? 'Unavailable'.tl
                  : '…',
            ),
            trailing: TextButton(
              onPressed: () async {
                try {
                  await ImageEnhancementCache.shared.clear();
                  if (mounted) setState(() {});
                } catch (error) {
                  if (mounted) {
                    context.showMessage(
                      message: 'Failed to clear cache: @error'.tlParams({
                        'error': error,
                      }),
                    );
                  }
                }
              },
              child: Text('Clear'.tl),
            ),
          ),
        ).toSliver(),
        EnhancementCacheLimitSetting(
          onChanged: () => setState(() {}),
        ).toSliver(),
        CallbackSetting(
          title: SettingEntry.clearCache.title,
          actionTitle: 'Clear'.tl,
          callback: () async {
            final loadingDialog = showLoadingDialog(
              App.rootContext,
              allowCancel: false,
            );
            Object? error;
            try {
              final failures = await clearStorageCaches(
                ImageEnhancementCache.shared.clear,
                () async {
                  await CacheManager().clear();
                },
              );
              if (failures.isNotEmpty) error = failures.join('\n');
            } catch (exception, stack) {
              Log.error('Clear cache', exception, stack);
              error = exception;
            } finally {
              loadingDialog.close();
            }
            if (!mounted) return;
            context.showMessage(
              message: error == null
                  ? 'Cache cleared'.tl
                  : 'Failed to clear cache: @error'.tlParams({'error': error}),
            );
            setState(() {});
          },
        ).markSetting(context, SettingEntry.clearCache).toSliver(),
        CallbackSetting(
          title: SettingEntry.cacheLimit.title,
          subtitle: "${appdata.settings['cacheSize']} MB",
          callback: () {
            showInputDialog(
              context: context,
              title: 'Set Cache Limit'.tl,
              hintText: 'Size in MB'.tl,
              inputValidator: RegExp(r'^\d+$'),
              onConfirm: (value) {
                final limit = int.parse(value);
                appdata.settings['cacheSize'] = limit;
                appdata.saveData();
                setState(() {});
                CacheManager().setLimitSize(limit);
                return null;
              },
            );
          },
          actionTitle: 'Set'.tl,
        ).markSetting(context, SettingEntry.cacheLimit).toSliver(),
      ], sliverRows: true),
    );
  }
}
