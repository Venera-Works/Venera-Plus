import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/storage/storage.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import 'content_sources_page.dart';
import 'data_sync_schedule_fields.dart';
import 'setting_components.dart';

class SyncSettings extends StatefulWidget {
  const SyncSettings({super.key});

  @override
  State<SyncSettings> createState() => _SyncSettingsState();
}

class _SyncSettingsState extends State<SyncSettings> {
  final _storage = RemoteStorageAccounts.instance;
  final _sync = DataSync();
  bool _importing = false;

  Future<void> _manageAccounts() async {
    final result = await context.to<(StorageAccount, StorageAccountPurpose)>(
      () => StorageAccountsPage(selectPurposeOnAdd: true),
    );
    if (!mounted || result == null) return;
    final (account, purpose) = result;
    switch (purpose) {
      case StorageAccountPurpose.library:
        context.to(() => ContentSourcesPage(initialAccountId: account.id));
      case StorageAccountPurpose.sync:
        await showDataSyncSettings(context, initialAccount: account);
      case StorageAccountPurpose.archive:
        await showPopUpWidget(
          context,
          _BackupWebdavSetting(initialAccount: account),
        );
    }
  }

  Future<void> _showBackupSettings([SettingSearchRequest? request]) async {
    await _storage.migrateLegacyWebDavLocations();
    if (mounted) {
      await showPopUpWidget(
        context,
        SettingSearchScope(
          request: request,
          child: const _BackupWebdavSetting(),
        ),
      );
    }
  }

  String _locationSummary(String key) {
    final raw = appdata.settings[key];
    if (raw is! Map) return 'Not Configured'.tl;
    final location = RemoteLocation.fromJson(raw);
    final account = _storage.account(location.accountId);
    return '${account?.name ?? 'Account unavailable'.tl} · ${location.directory}';
  }

  Future<void> _importData() async {
    if (_importing) return;
    _importing = true;
    Directory? workspace;
    LoadingDialogController? progress;
    var reload = false;
    String? message;
    try {
      final source = await selectFile(ext: ['venera', 'picadata']);
      if (source == null || !mounted) return;
      final pica = source.name.toLowerCase().endsWith('.picadata');
      var confirmed = false;
      await showConfirmDialog(
        context: context,
        title: 'Import App Data'.tl,
        content: [
          source.name,
          if (pica)
            'This backup merges local favorites and image favorites and may update matching reading history.'
                .tl
          else
            'This backup can restore cloud account credentials and sync locations, and replace app settings, reading history, local favorites, login cookies and comic sources.'
                .tl,
        ].join('\n\n'),
        confirmText: 'Import',
        btnColor: context.colorScheme.error,
        onConfirm: () => confirmed = true,
      );
      if (!confirmed || !mounted) return;
      progress = showLoadingDialog(
        context,
        allowCancel: false,
        barrierDismissible: false,
      );
      workspace = await Directory(App.cachePath).createTemp('import-data-');
      final copy = File(FilePath.join(workspace.path, 'backup'));
      await source.saveTo(copy.path);
      reload = true;
      if (pica) {
        await importPicaData(copy);
      } else if (!await _sync.importLocalBackup(copy)) {
        reload = false;
        message = 'Sync is currently in progress'.tl;
        return;
      }
      message = 'Import complete'.tl;
    } catch (error, stack) {
      Log.error('Import data', error.toString(), stack);
      message = 'Failed to import data'.tl;
    } finally {
      await workspace?.deleteIgnoreError(recursive: true);
      progress?.close();
      _importing = false;
      if (message != null && mounted) context.showMessage(message: message);
      if (reload) App.forceRebuild();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_storage, _sync, appdata.settings]),
      builder: (context, _) {
        final accounts = _storage.accounts;
        final rawBangumiUsername = appdata.settings['bangumiUsername'];
        final bangumiUsername = rawBangumiUsername is String
            ? rawBangumiUsername
            : '';
        final status = _sync.statusSnapshot;
        final mode = switch (DataSync.mode) {
          DataSyncMode.manual => 'Manual'.tl,
          DataSyncMode.realtime => 'Real-time'.tl,
          DataSyncMode.scheduled => 'Scheduled'.tl,
        };
        final syncStatus = status.isSyncing
            ? 'Syncing Data'.tl
            : status.lastError != null
            ? '${'Last sync failed'.tl}: ${status.lastError}'
            : status.lastSyncTime > 0
            ? '${'Last synced'.tl}: ${status.formattedLastSyncTime}'
            : 'Not synced yet'.tl;
        return SmoothCustomScrollView(
          slivers: settingsSlivers(context, [
            SliverAppbar(title: Text('Sync'.tl)),
            SettingPartTitle(
              title: 'Cloud Accounts'.tl,
              icon: Icons.cloud_outlined,
            ),
            ListTile(
              title: Text(
                '@count accounts'.tlParams({'count': accounts.length}),
              ),
              subtitle: Text(
                accounts.isEmpty
                    ? 'Add Cloud Storage Account'.tl
                    : accounts.map((account) => account.name).join(' · '),
              ),
              trailing: const Icon(Icons.arrow_right),
              onTap: _manageAccounts,
            ).markSetting(context, SettingEntry.accounts),
            SettingPartTitle(
              title: 'Cloud Services'.tl,
              icon: Icons.cloud_sync_outlined,
            ),
            ListTile(
              key: const Key('data-sync-entry'),
              title: Text(SettingEntry.appDataSync.title),
              subtitle: Text(
                '${_locationSummary('syncRemoteLocation')}'
                '${status.isConfigured ? '\n$mode · $syncStatus' : ''}',
              ),
              trailing: const Icon(Icons.arrow_right),
              onTap: () => showDataSyncSettings(context),
            ).markSetting(
              context,
              SettingEntry.appDataSync,
              open: () => showDataSyncSettings(
                context,
                request: SettingSearchScope.of(context),
              ),
            ),
            ListTile(
              key: const Key('comic-backup-entry'),
              title: Text(SettingEntry.comicArchiveBackup.title),
              subtitle: Text(_locationSummary('backupRemoteLocation')),
              trailing: const Icon(Icons.arrow_right),
              onTap: () => _showBackupSettings(),
            ).markSetting(
              context,
              SettingEntry.comicArchiveBackup,
              open: () => _showBackupSettings(SettingSearchScope.of(context)),
            ),
            SettingPartTitle(
              title: 'Progress Tracking'.tl,
              icon: Icons.track_changes_outlined,
            ),
            CallbackSetting(
              key: const Key('bangumi-settings-entry'),
              title: SettingEntry.bangumi.title,
              subtitle: bangumiUsername.isEmpty
                  ? 'Not connected'.tl
                  : bangumiUsername,
              callback: () =>
                  showPopUpWidget(context, const BangumiSettingsPage()),
              actionTitle: 'Set'.tl,
            ).markSetting(context, SettingEntry.bangumi),
            SettingPartTitle(
              title: 'Local Backup'.tl,
              icon: Icons.save_alt_outlined,
            ),
            CallbackSetting(
              title: SettingEntry.exportAppData.title,
              subtitle:
                  'Backups can contain login credentials. Keep them private.'
                      .tl,
              callback: () async {
                final controller = showLoadingDialog(context);
                final file = await exportAppData(false);
                await saveFile(filename: 'data.venera', file: file);
                controller.close();
              },
              actionTitle: 'Export'.tl,
            ).markSetting(context, SettingEntry.exportAppData),
            CallbackSetting(
              title: SettingEntry.importAppData.title,
              callback: _importData,
              actionTitle: 'Import'.tl,
            ).markSetting(context, SettingEntry.importAppData),
          ]),
        );
      },
    );
  }
}

Widget _cloudSettingsForm(
  BuildContext context, {
  required String title,
  required Widget location,
  required List<Widget> children,
  required bool testing,
  required VoidCallback onTest,
  required VoidCallback onSave,
  Key? saveKey,
  bool archive = false,
}) {
  final modern = context.modernTheme != null;
  final test = OutlinedButton(
    style: modern ? null : actionButtonStyle,
    onPressed: testing ? null : onTest,
    child: ButtonLoadingContent(
      isLoading: testing,
      child: Text('Test Connection'.tl),
    ),
  );
  final save = FilledButton(
    key: saveKey,
    style: modern ? null : actionButtonStyle,
    onPressed: testing ? null : onSave,
    child: ButtonLoadingContent(isLoading: testing, child: Text('Save'.tl)),
  );
  final actions = Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [test, const SizedBox(height: 8), save],
  );
  final content = modern
      ? ColoredBox(
          color: context.colorScheme.surface,
          child: SmoothCustomScrollView(
            slivers: [
              SettingPartTitle(
                title: archive
                    ? 'Backup destination'.tl
                    : 'Sync destination'.tl,
                icon: archive
                    ? Icons.drive_folder_upload_outlined
                    : Icons.cloud_sync_outlined,
              ),
              SliverToBoxAdapter(
                child: SettingsPanel(
                  children: [
                    Padding(padding: const EdgeInsets.all(16), child: location),
                  ],
                ),
              ),
              SettingPartTitle(
                title: archive ? 'Comic Archive'.tl : 'Sync mode'.tl,
                icon: archive
                    ? Icons.inventory_2_outlined
                    : Icons.schedule_outlined,
              ),
              SliverToBoxAdapter(
                child: SettingsPanel(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: children,
                      ),
                    ),
                  ],
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
                  child: LayoutBuilder(
                    builder: (context, constraints) =>
                        constraints.maxWidth <
                            344 *
                                MediaQuery.textScalerOf(context).scale(16) /
                                16
                        ? actions
                        : Row(
                            children: [
                              Expanded(child: test),
                              const SizedBox(width: 12),
                              Expanded(child: save),
                            ],
                          ),
                  ),
                ),
              ),
            ],
          ),
        )
      : SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            crossAxisAlignment: archive
                ? CrossAxisAlignment.stretch
                : CrossAxisAlignment.center,
            children: [
              location,
              ...children,
              const SizedBox(height: 16),
              actions,
            ],
          ),
        );
  return PopUpWidgetScaffold(
    title: title,
    body: AbsorbPointer(absorbing: testing, child: content),
  );
}

Widget _cloudSettingsNotice(BuildContext context, String message, {Key? key}) {
  final theme = Theme.of(context);
  final colors = theme.colorScheme;
  return Container(
    key: key,
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: colors.primaryContainer,
      borderRadius: BorderRadius.circular(
        context.modernTheme?.controlRadius ?? 8,
      ),
    ),
    child: Row(
      children: [
        Icon(Icons.info_outline, size: 20, color: colors.onPrimaryContainer),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            message,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onPrimaryContainer,
            ),
          ),
        ),
      ],
    ),
  );
}

class _WebdavSetting extends StatefulWidget {
  const _WebdavSetting({this.initialAccount});
  final StorageAccount? initialAccount;

  @override
  State<_WebdavSetting> createState() => _WebdavSettingState();
}

Future<void> showDataSyncSettings(
  BuildContext context, {
  StorageAccount? initialAccount,
  SettingSearchRequest? request,
}) async {
  final sync = DataSync();
  if (sync.isSyncing) {
    context.showMessage(message: 'Sync is currently in progress'.tl);
    return;
  }
  await RemoteStorageAccounts.instance.migrateLegacyWebDavLocations();
  if (context.mounted) {
    await showPopUpWidget(
      context,
      SettingSearchScope(
        request: request,
        child: _WebdavSetting(initialAccount: initialAccount),
      ),
    );
  }
}

class _WebdavSettingState extends State<_WebdavSetting> {
  String disableSync = '';
  DataSyncMode syncMode = DataSyncMode.realtime;
  int syncInterval = 30;
  late final TextEditingController fieldsController;
  bool isTesting = false;
  StorageAccount? remoteAccount;
  String remoteDirectory = '/VeneraPlus/';

  RemoteLocation? get _location {
    final account = remoteAccount;
    return account == null
        ? null
        : RemoteLocation(
            accountId: account.id,
            directory: remoteDirectory,
          ).normalized();
  }

  @override
  void initState() {
    super.initState();
    disableSync = appdata.settings['disableSyncFields'] as String? ?? '';
    fieldsController = TextEditingController(text: disableSync);
    syncInterval = DataSync.intervalMinutes;
    final raw = appdata.settings['syncRemoteLocation'];
    if (raw is Map) {
      final location = RemoteLocation.fromJson(raw);
      remoteAccount = RemoteStorageAccounts.instance.account(
        location.accountId,
      );
      remoteDirectory = location.directory;
      syncMode = DataSync.mode;
    }
    if (widget.initialAccount != null) {
      remoteAccount = widget.initialAccount;
      remoteDirectory = '/VeneraPlus/';
    }
  }

  @override
  void dispose() {
    fieldsController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final location = RemoteLocationFields(
      accountId: remoteAccount?.id,
      directories: remoteAccount == null ? const [] : [remoteDirectory],
      allowNone: true,
      onChanged: (account, directories) => setState(() {
        remoteAccount = account;
        remoteDirectory = directories.isEmpty
            ? '/VeneraPlus/'
            : directories.single;
      }),
    );
    final schedule = DataSyncScheduleFields(
      mode: syncMode,
      minutes: syncInterval,
      onModeChanged: (value) => setState(() => syncMode = value),
      onIntervalChanged: (value) => setState(() => syncInterval = value),
    ).markSetting(context, SettingEntry.syncTiming);
    final exclusions = ExpansionTile(
      tilePadding: EdgeInsets.zero,
      shape: modern ? const Border() : null,
      childrenPadding: modern ? const EdgeInsets.only(top: 6, bottom: 8) : null,
      title: Text(SettingEntry.exclusions.title),
      children: [
        TextField(
          decoration: InputDecoration(
            labelText: "Skip Setting Fields (Optional)".tl,
            hintText: "field0, field1, field2, ...",
            hintStyle: TextStyle(color: Theme.of(context).hintColor),
            isDense: true,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(
                context.modernTheme?.controlRadius ?? 10,
              ),
            ),
            suffixIcon: IconButton(
              tooltip: 'Help'.tl,
              icon: const Icon(Icons.help_outline),
              onPressed: () {
                showDialog(
                  context: context,
                  builder: (_) => ContentDialog(
                    title: "Skip Setting Fields".tl,
                    content: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "When sync data, skip certain setting fields, which means these won't be uploaded / override."
                                .tl,
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  "See source code for available fields.".tl,
                                ),
                              ),
                              Align(
                                alignment: Alignment.centerRight,
                                child: IconButton(
                                  tooltip: 'Open in Browser'.tl,
                                  icon: const Icon(Icons.open_in_new),
                                  onPressed: () {
                                    launchUrlString(
                                      "https://github.com/Venera-Works/Venera-Plus/blob/main/lib/foundation/appdata.dart#L335",
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          controller: fieldsController,
          onChanged: (value) => disableSync = value,
        ),
      ],
    ).markSetting(context, SettingEntry.exclusions);
    final manualNotice = syncMode == DataSyncMode.manual
        ? _cloudSettingsNotice(
            context,
            'Sync only when you choose upload or download.'.tl,
            key: const Key('data-sync-mode-notice'),
          )
        : null;
    return _cloudSettingsForm(
      context,
      title: 'App Data Sync'.tl,
      location: location,
      testing: isTesting,
      onTest: testConnection,
      onSave: _save,
      saveKey: const Key('data-sync-save'),
      children: [
        if (!modern) const SizedBox(height: 12),
        schedule,
        const SizedBox(height: 12),
        exclusions,
        ?manualNotice,
      ],
    );
  }

  Future<bool?> _chooseInitialUpload() async {
    if (!mounted) return null;
    final target = 'Sync target: @target'.tlParams({
      'target': '${remoteAccount!.name} · ${_location!.directory}',
    });
    final choice = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => ContentDialog(
        title: 'Cloud snapshot found'.tl,
        content: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            [
              target,
              'Upload to keep local data, or download to restore from the cloud.'
                  .tl,
            ].join('\n\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text('Cancel'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('Upload'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('Download'.tl),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return null;
    var confirmed = false;
    await showConfirmDialog(
      context: context,
      title: choice ? 'Upload to Cloud'.tl : 'Restore from Cloud'.tl,
      content: [
        target,
        choice
            ? 'Uploading will make local data the latest cloud snapshot. Other devices may restore this data on their next sync.'
                  .tl
            : 'Restoring the cloud snapshot will overwrite local app data, including reading history and local favorites.'
                  .tl,
      ].join('\n\n'),
      confirmText: choice ? 'Upload' : 'Download',
      btnColor: context.colorScheme.error,
      onConfirm: () => confirmed = true,
    );
    return confirmed && mounted ? choice : null;
  }

  Future<void> _save() async {
    if (isTesting) return;
    setState(() => isTesting = true);
    try {
      final location = _location;
      final sync = DataSync();
      if (sync.isSyncing) {
        context.showMessage(message: 'Sync is currently in progress'.tl);
        return;
      }
      final result = await sync.configure(
        config: const [],
        excludedFields: disableSync,
        syncMode: syncMode,
        minutes: syncInterval,
        chooseInitialUpload: _chooseInitialUpload,
        remoteLocation: location,
      );
      if (!mounted || result.dataOrNull == false) return;
      if (result.error) {
        context.showMessage(
          message: result.errorMessage?.tl ?? 'Saved Failed'.tl,
        );
        return;
      }

      context.showMessage(message: 'Saved'.tl);
      Navigator.of(context, rootNavigator: true).pop();
    } catch (error, stack) {
      Log.error('Data Sync', error.toString(), stack);
      if (mounted) context.showMessage(message: 'Saved Failed'.tl);
    } finally {
      if (mounted) setState(() => isTesting = false);
    }
  }

  Future<void> testConnection() async {
    if (isTesting) return;
    final account = remoteAccount;
    if (account == null) {
      context.showMessage(message: 'Select an account'.tl);
      return;
    }
    setState(() => isTesting = true);
    Res<bool> result;
    final accounts = RemoteStorageAccounts.instance;
    final store = accounts.storeFor(account.id);
    try {
      await store.list(remoteDirectory);
      result = const Res(true);
    } catch (error) {
      result = Res.error(error.toString());
    } finally {
      accounts.release(store);
    }
    if (!mounted) return;
    setState(() {
      isTesting = false;
    });
    if (result.error) {
      context.showMessage(message: result.errorMessage!.tl);
    } else {
      context.showMessage(message: 'Directory listing succeeded'.tl);
    }
  }
}

class _BackupWebdavSetting extends StatefulWidget {
  const _BackupWebdavSetting({this.initialAccount});
  final StorageAccount? initialAccount;

  @override
  State<_BackupWebdavSetting> createState() => _BackupWebdavSettingState();
}

class _BackupWebdavSettingState extends State<_BackupWebdavSetting> {
  bool isTesting = false;
  StorageAccount? remoteAccount;
  String remoteDirectory = '/venera_backup/';

  @override
  void initState() {
    super.initState();
    final location = BackupConfig.remoteLocation;
    if (location != null) {
      remoteAccount = RemoteStorageAccounts.instance.account(
        location.accountId,
      );
      remoteDirectory = location.directory;
    }
    if (widget.initialAccount != null) {
      remoteAccount = widget.initialAccount;
      remoteDirectory = '/venera_backup/';
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = BackupConfig.fromSettings();
    final modern = context.modernTheme != null;
    final saved = config.location;
    final savedAccount = saved == null
        ? null
        : RemoteStorageAccounts.instance.account(saved.accountId);
    return _cloudSettingsForm(
      context,
      title: 'Comic Archive Backup'.tl,
      location: RemoteLocationFields(
        accountId: remoteAccount?.id,
        directories: remoteAccount == null ? const [] : [remoteDirectory],
        allowNone: true,
        onChanged: (account, directories) => setState(() {
          remoteAccount = account;
          remoteDirectory = directories.isEmpty
              ? '/venera_backup/'
              : directories.single;
        }),
      ),
      testing: isTesting,
      onTest: testConnection,
      onSave: save,
      archive: true,
      children: [
        if (!modern) const SizedBox(height: 16),
        _cloudSettingsNotice(
          context,
          'This is only used for CBZ archive backup and restore.'.tl,
        ),
        if (modern) const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.archive_outlined),
          title: SettingTitle(
            title: SettingEntry.browseBackups.title,
            help: 'Use the saved backup location.'.tl,
          ),
          subtitle: !modern
              ? null
              : Text(
                  saved != null
                      ? '${savedAccount?.name ?? 'Account unavailable'.tl} · ${saved.directory}'
                      : config.isValid
                      ? config.remotePath
                      : 'Not Configured'.tl,
                ),
          trailing: const Icon(Icons.arrow_right),
          enabled: config.isValid,
          onTap: config.isValid
              ? () => context.to(() => const ComicArchivePage())
              : null,
        ).markSetting(context, SettingEntry.browseBackups),
      ],
    );
  }

  Future<void> testConnection() async {
    if (isTesting) return;
    final account = remoteAccount;
    if (account == null) {
      context.showMessage(message: 'Select an account'.tl);
      return;
    }
    setState(() => isTesting = true);
    Res<bool> result;
    final accounts = RemoteStorageAccounts.instance;
    final store = accounts.storeFor(account.id);
    try {
      await store.list(remoteDirectory);
      result = const Res(true);
    } catch (error) {
      result = Res.error(error.toString());
    } finally {
      accounts.release(store);
    }
    if (!mounted) return;
    setState(() {
      isTesting = false;
    });
    if (result.error) {
      context.showMessage(message: result.errorMessage!.tl);
    } else {
      context.showMessage(message: 'Directory listing succeeded'.tl);
    }
  }

  Future<void> save() async {
    if (isTesting) return;
    setState(() => isTesting = true);
    final account = remoteAccount;
    final location = account == null
        ? null
        : RemoteLocation(
            accountId: account.id,
            directory: remoteDirectory,
          ).normalized();
    try {
      await ComicBackupManager.cancelActiveTasks();
      if (!mounted) return;
      if (location != null) {
        final accounts = RemoteStorageAccounts.instance;
        final store = accounts.storeFor(location.accountId);
        try {
          await store.list(location.directory);
        } finally {
          accounts.release(store);
        }
      }
      final previous = BackupConfig.remoteLocation;
      final legacy = appdata.settings['backupWebdav'];
      if (previous?.accountId != location?.accountId ||
          previous?.directory != location?.directory ||
          (location == null && legacy is List && legacy.isNotEmpty)) {
        appdata.settings['backupRemoteLocation'] = location?.toJson();
        appdata.settings['backupWebdav'] = const [];
        await appdata.saveData(
          syncStorageAccountsEnabled &&
              appdata.isSettingSyncAllowed('backupRemoteLocation'),
        );
      }
      if (!mounted) return;
      context.showMessage(message: 'Saved'.tl);
      App.rootPop();
    } catch (error) {
      if (mounted) context.showMessage(message: error.toString().tl);
    } finally {
      if (mounted) setState(() => isTesting = false);
    }
  }
}
