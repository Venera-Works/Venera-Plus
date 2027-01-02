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

Widget _guardSettingsDraft(
  BuildContext context, {
  required bool dirty,
  required bool saving,
  required Widget child,
}) {
  return PopScope<void>(
    canPop: !dirty && !saving,
    onPopInvokedWithResult: (didPop, _) async {
      if (didPop) return;
      if (saving) {
        context.showMessage(message: 'Saving changes, please wait.'.tl);
        return;
      }
      if (!dirty) return;
      var discard = false;
      await showConfirmDialog(
        context: context,
        title: 'Discard unsaved changes?'.tl,
        content: 'Leaving this page will discard your unsaved changes.'.tl,
        confirmText: 'Discard changes',
        onConfirm: () => discard = true,
      );
      if (discard &&
          context.mounted &&
          ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    },
    child: child,
  );
}

class CloudAccountsSettings extends StatelessWidget {
  const CloudAccountsSettings({super.key});

  @override
  Widget build(BuildContext context) => StorageAccountsPage(
    title: Text(
      SettingEntry.accounts.title,
    ).markSetting(context, SettingEntry.accounts),
    onPurposeSelected: (account, purpose) async {
      switch (purpose) {
        case StorageAccountPurpose.library:
          await context.to(
            () => ContentSourcesPage(initialAccountId: account.id),
          );
        case StorageAccountPurpose.sync:
          await showDataSyncSettings(context, initialAccount: account);
        case StorageAccountPurpose.archive:
          await showPopUpWidget(
            context,
            _BackupWebdavSetting(initialAccount: account),
          );
      }
    },
  );
}

class BangumiServiceSettings extends StatefulWidget {
  const BangumiServiceSettings({
    super.key,
    this.onDirtyChanged,
    this.onSavingChanged,
  });

  final ValueChanged<bool>? onDirtyChanged;
  final ValueChanged<bool>? onSavingChanged;

  @override
  State<BangumiServiceSettings> createState() => _BangumiServiceSettingsState();
}

class _BangumiServiceSettingsState extends State<BangumiServiceSettings> {
  bool _dirty = false;
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final page = BangumiSettingsPage(
      pageBuilder: (account, features, server) => Scaffold(
        body: SmoothCustomScrollView(
          slivers: settingsSlivers(context, [
            const SliverAppbar(title: Text('Bangumi')),
            SettingPartTitle(title: 'Account'.tl, icon: Icons.person_outline),
            Padding(padding: const EdgeInsets.all(16), child: account),
            SettingPartTitle(title: 'Features'.tl, icon: Icons.tune),
            ...features,
            SettingPartTitle(title: 'Server'.tl, icon: Icons.dns_outlined),
            Padding(padding: const EdgeInsets.all(16), child: server),
          ]),
        ),
      ),
      markField: (field, child) => child.markSetting(context, switch (field) {
        BangumiSettingsField.server => SettingEntry.bangumiServer,
        BangumiSettingsField.token => SettingEntry.bangumi,
        BangumiSettingsField.autoSync => SettingEntry.bangumiAutoSync,
        BangumiSettingsField.metadata => SettingEntry.bangumiMetadata,
      }),
      onTokenEdited: (dirty) {
        if (_dirty == dirty) return;
        setState(() => _dirty = dirty);
        widget.onDirtyChanged?.call(dirty);
      },
      onSavingChanged: (saving) {
        setState(() => _saving = saving);
        widget.onSavingChanged?.call(saving);
      },
    );
    return widget.onDirtyChanged == null
        ? _guardSettingsDraft(
            context,
            dirty: _dirty,
            saving: _saving,
            child: page,
          )
        : page;
  }
}

class BackupSettings extends StatefulWidget {
  const BackupSettings({super.key});

  @override
  State<BackupSettings> createState() => _BackupSettingsState();
}

class _BackupSettingsState extends State<BackupSettings> {
  final _storage = RemoteStorageAccounts.instance;
  final _sync = DataSync();
  bool _importing = false;

  Future<void> _showBackupSettings() async {
    await _storage.migrateLegacyWebDavLocations();
    if (mounted) {
      await showPopUpWidget(context, const _BackupWebdavSetting());
    }
  }

  String _locationSummary(BackupConfig config) {
    final location = config.location;
    if (location == null) {
      return config.isValid ? config.remotePath : 'Not Configured'.tl;
    }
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
      listenable: Listenable.merge([_storage, appdata.settings]),
      builder: (context, _) {
        final config = BackupConfig.fromSettings();
        return SmoothCustomScrollView(
          slivers: settingsSlivers(context, [
            SliverAppbar(title: Text('Backup'.tl)),
            SettingPartTitle(
              title: 'App data'.tl,
              icon: Icons.save_alt_outlined,
            ),
            CallbackSetting(
              title: SettingEntry.exportAppData.title,
              subtitle:
                  'Backups can contain login credentials. Keep them private.'
                      .tl,
              callback: () async {
                final controller = showLoadingDialog(context);
                try {
                  final file = await exportAppData(false);
                  if (!controller.closed) {
                    await saveFile(filename: 'data.venera', file: file);
                  }
                } finally {
                  controller.close();
                }
              },
              actionTitle: 'Export'.tl,
            ).markSetting(context, SettingEntry.exportAppData),
            CallbackSetting(
              title: SettingEntry.importAppData.title,
              callback: _importData,
              actionTitle: 'Import'.tl,
            ).markSetting(context, SettingEntry.importAppData),
            SettingPartTitle(
              title: 'Comic files'.tl,
              icon: Icons.inventory_2_outlined,
            ),
            ListTile(
              key: const Key('comic-backup-entry'),
              title: Text(SettingEntry.comicArchiveBackup.title),
              trailing: const Icon(Icons.arrow_right),
              onTap: _showBackupSettings,
            ).markSetting(context, SettingEntry.comicArchiveBackup),
            ListTile(
              title: SettingTitle(
                title: SettingEntry.browseBackups.title,
                help: 'Use the saved backup location.'.tl,
              ),
              subtitle: Text(_locationSummary(config)),
              trailing: const Icon(Icons.arrow_right),
              enabled: config.isValid,
              onTap: config.isValid
                  ? () => context.to(() => const ComicArchivePage())
                  : null,
            ).markSetting(context, SettingEntry.browseBackups),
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
  Widget? exclusions,
  bool archive = false,
  bool embedded = false,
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
  Widget section(Widget child) {
    final padded = Padding(padding: const EdgeInsets.all(16), child: child);
    return SliverToBoxAdapter(
      child: modern ? SettingsPanel(children: [padded]) : padded,
    );
  }

  final content = SmoothCustomScrollView(
    slivers: [
      SettingPartTitle(
        title: archive ? 'Backup destination'.tl : 'Sync destination'.tl,
        icon: archive
            ? Icons.drive_folder_upload_outlined
            : Icons.cloud_sync_outlined,
      ),
      section(location),
      SettingPartTitle(
        title: archive ? 'Comic files'.tl : 'Sync schedule'.tl,
        icon: archive ? Icons.inventory_2_outlined : Icons.schedule_outlined,
      ),
      section(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
      if (exclusions != null) ...[
        SettingPartTitle(title: 'Advanced'.tl, icon: Icons.tune),
        section(exclusions),
      ],
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
          child: LayoutBuilder(
            builder: (context, constraints) =>
                constraints.maxWidth <
                    344 * MediaQuery.textScalerOf(context).scale(16) / 16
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
  );
  // 提交后也暂停键盘输入，避免将请求发出后才编辑的值标记为已保存。
  final body = ExcludeFocus(
    excluding: testing,
    child: AbsorbPointer(absorbing: testing, child: content),
  );
  return embedded
      ? Scaffold(
          appBar: Appbar(title: Text(title)),
          body: body,
        )
      : PopUpWidgetScaffold(title: title, body: body);
}

void _closeSettingsPopup(BuildContext context) {
  // 弹窗自带内层导航器，异步保存结束时可能已经在播放关闭动画。
  final popup = context
      .getElementForInheritedWidgetOfExactType<PopupIndicatorWidget>();
  if (popup != null && ModalRoute.isCurrentOf(popup) == true) {
    Navigator.of(popup).pop();
  }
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

class SyncSettings extends StatefulWidget {
  const SyncSettings({super.key, this.onDirtyChanged, this.onSavingChanged})
    : _initialAccount = null,
      _embedded = true;

  const SyncSettings._popup(this._initialAccount)
    : onDirtyChanged = null,
      onSavingChanged = null,
      _embedded = false;

  final ValueChanged<bool>? onDirtyChanged;
  final ValueChanged<bool>? onSavingChanged;
  final StorageAccount? _initialAccount;
  final bool _embedded;

  @override
  State<SyncSettings> createState() => _SyncSettingsState();
}

Future<void> showDataSyncSettings(
  BuildContext context, {
  StorageAccount? initialAccount,
}) async {
  final sync = DataSync();
  if (sync.isSyncing) {
    context.showMessage(message: 'Sync is currently in progress'.tl);
    return;
  }
  await RemoteStorageAccounts.instance.migrateLegacyWebDavLocations();
  if (context.mounted) {
    await showPopUpWidget(context, SyncSettings._popup(initialAccount));
  }
}

class _SyncSettingsState extends State<SyncSettings> {
  final _sync = DataSync();
  String disableSync = '';
  DataSyncMode syncMode = DataSyncMode.realtime;
  int syncInterval = 30;
  final fieldsController = TextEditingController();
  bool isTesting = false;
  bool _saving = false;
  StorageAccount? remoteAccount;
  String remoteDirectory = '/VeneraPlus/';
  late (String?, String, DataSyncMode, int, String) _saved;

  (String?, String, DataSyncMode, int, String) get _draft =>
      (remoteAccount?.id, remoteDirectory, syncMode, syncInterval, disableSync);

  void _edit(VoidCallback change) {
    final wasDirty = _draft != _saved;
    setState(change);
    final dirty = _draft != _saved;
    if (dirty != wasDirty) widget.onDirtyChanged?.call(dirty);
  }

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
    _loadSettings();
    if (widget._embedded) _sync.addListener(_syncChanged);
    if (widget._initialAccount != null) {
      remoteAccount = widget._initialAccount;
      remoteDirectory = '/VeneraPlus/';
    }
  }

  void _loadSettings() {
    disableSync = appdata.settings['disableSyncFields'] as String? ?? '';
    if (fieldsController.text != disableSync) {
      fieldsController.text = disableSync;
    }
    syncInterval = DataSync.intervalMinutes;
    final raw = appdata.settings['syncRemoteLocation'];
    if (raw is Map) {
      final location = RemoteLocation.fromJson(raw);
      remoteAccount = RemoteStorageAccounts.instance.account(
        location.accountId,
      );
      remoteDirectory = location.directory;
      syncMode = DataSync.mode;
    } else {
      remoteAccount = null;
      remoteDirectory = '/VeneraPlus/';
      syncMode = DataSyncMode.realtime;
    }
    _saved = _draft;
  }

  void _syncChanged() {
    // 顶栏也能完成首次配置。仅刷新未编辑的表单，保留当前草稿。
    setState(() {
      if (!isTesting && !_saving && !_sync.isSyncing && _draft == _saved) {
        _loadSettings();
      }
    });
  }

  @override
  void dispose() {
    if (widget._embedded) _sync.removeListener(_syncChanged);
    fieldsController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final location = RemoteLocationFields(
      key: const Key('data-sync-entry'),
      accountId: remoteAccount?.id,
      directories: remoteAccount == null ? const [] : [remoteDirectory],
      allowNone: true,
      onChanged: (account, directories) => _edit(() {
        remoteAccount = account;
        remoteDirectory = directories.isEmpty
            ? '/VeneraPlus/'
            : directories.single;
      }),
    ).markSetting(context, SettingEntry.appDataSync);
    final schedule = DataSyncScheduleFields(
      mode: syncMode,
      minutes: syncInterval,
      onModeChanged: (value) => _edit(() => syncMode = value),
      onIntervalChanged: (value) => _edit(() => syncInterval = value),
    ).markSetting(context, SettingEntry.syncTiming);
    final exclusions = ExpansionTile(
      initiallyExpanded:
          SettingSearchScope.of(context)?.target == SettingEntry.exclusions,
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
                                      "https://github.com/Venera-Works/Venera-Plus/blob/main/lib/foundation/appdata.dart",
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
          onChanged: (value) => _edit(() => disableSync = value),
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
    final page = _cloudSettingsForm(
      context,
      title: widget._embedded ? 'Sync'.tl : 'App Data Sync'.tl,
      embedded: widget._embedded,
      location: widget._embedded
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [_syncStatus(), const SizedBox(height: 16), location],
            )
          : location,
      testing: isTesting || _saving,
      onTest: testConnection,
      onSave: _save,
      saveKey: const Key('data-sync-save'),
      exclusions: exclusions,
      children: [
        schedule,
        if (manualNotice != null) ...[const SizedBox(height: 12), manualNotice],
      ],
    );
    return widget.onDirtyChanged == null
        ? _guardSettingsDraft(
            context,
            dirty: widget._embedded && _draft != _saved,
            saving: _saving,
            child: page,
          )
        : page;
  }

  Widget _syncStatus() {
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
    return _cloudSettingsNotice(
      context,
      status.isConfigured
          ? '$mode · $syncStatus'
          : 'Sync settings, favorites and reading records; comic images are excluded.'
                .tl,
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
    if (isTesting || _saving) return;
    setState(() => _saving = true);
    widget.onSavingChanged?.call(true);
    try {
      final location = _location;
      if (_sync.isSyncing) {
        context.showMessage(message: 'Sync is currently in progress'.tl);
        return;
      }
      final result = await _sync.configure(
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
      if (widget._embedded) {
        _edit(() {
          syncMode = DataSync.mode;
          syncInterval = DataSync.intervalMinutes;
          _saved = _draft;
        });
      } else {
        _closeSettingsPopup(context);
      }
    } catch (error, stack) {
      Log.error('Data Sync', error.toString(), stack);
      if (mounted) context.showMessage(message: 'Saved Failed'.tl);
    } finally {
      if (mounted) {
        setState(() => _saving = false);
        widget.onSavingChanged?.call(false);
      }
    }
  }

  Future<void> testConnection() async {
    if (isTesting || _saving) return;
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
        _cloudSettingsNotice(
          context,
          'This is only used for CBZ archive backup and restore.'.tl,
        ),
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
      _closeSettingsPopup(context);
    } catch (error) {
      if (mounted) context.showMessage(message: error.toString().tl);
    } finally {
      if (mounted) setState(() => isTesting = false);
    }
  }
}
