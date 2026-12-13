import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/local_storage_migration.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

import 'setting_components.dart';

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
    if (_changingStoragePath) return;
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
    final message = switch ((error, migrationCancelled)) {
      (final error?, _) => 'Failed to change storage path: @error'.tlParams({
        'error': error,
      }),
      (null, true) =>
        'Storage migration cancelled. Your library remains in its original folder. Select the same destination to resume.'
            .tl,
      (null, false) => 'Path set successfully'.tl,
    };
    context.showMessage(message: message);
  }

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(title: Text('Storage'.tl)),
        SettingPartTitle(title: 'Local Comics'.tl, icon: Icons.folder_outlined),
        ListTile(
          title: Text('Storage Path'.tl),
          subtitle: Text(LocalManager().path, softWrap: false),
          trailing: IconButton(
            tooltip: 'Copy path'.tl,
            icon: const Icon(Icons.copy),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: LocalManager().path));
              context.showMessage(message: 'Path copied to clipboard'.tl);
            },
          ),
        ).toSliver(),
        CallbackSetting(
          title: 'Change Storage Path'.tl,
          actionTitle: 'Set'.tl,
          isLoading: _changingStoragePath,
          callback: _changeStoragePath,
        ).toSliver(),
        SettingPartTitle(title: 'Downloads'.tl, icon: Icons.download_outlined),
        SliderSetting(
          title: 'Download Threads'.tl,
          settingsIndex: 'downloadThreads',
          interval: 1,
          min: 1,
          max: 16,
        ).toSliver(),
        SwitchSetting(
          title: 'Skip unavailable images when downloading'.tl,
          settingKey: 'skipUnavailableDownloadImages',
        ).toSliver(),
        SettingPartTitle(
          title: 'Cache'.tl,
          icon: Icons.cleaning_services_outlined,
        ),
        ListTile(
          title: Text('Cache Size'.tl),
          subtitle: Text(bytesToReadableString(CacheManager().currentSize)),
        ).toSliver(),
        CallbackSetting(
          title: 'Clear Cache'.tl,
          actionTitle: 'Clear'.tl,
          callback: () async {
            final loadingDialog = showLoadingDialog(
              App.rootContext,
              allowCancel: false,
            );
            Object? error;
            try {
              await CacheManager().clear();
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
        ).toSliver(),
        CallbackSetting(
          title: 'Cache Limit'.tl,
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
        ).toSliver(),
      ],
    );
  }
}
