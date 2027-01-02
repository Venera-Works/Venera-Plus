import 'package:dio/dio.dart';
import 'package:venera_plus/foundation/sync_records.dart' show syncValuesEqual;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import 'google_drive_login.dart';
import 'token_import.dart';
import 'openlist_login.dart';
import 'quark_login.dart';

enum StorageAccountPurpose { library, sync, archive }

class _ProviderIcon extends StatelessWidget {
  const _ProviderIcon(this.driver);

  final String driver;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final icon = switch (driver) {
      'WebDAV' => Icons.dns_outlined,
      'GoogleDrive' => Icons.add_to_drive_outlined,
      'Onedrive' => Icons.cloud_outlined,
      'BaiduNetdisk' => Icons.cloud_circle_outlined,
      'Quark' => Icons.travel_explore,
      _ => Icons.cloud_queue,
    };
    return ExcludeSemantics(
      child: Container(
        width: 42,
        height: 42,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.primaryContainer,
          borderRadius: BorderRadius.circular(
            context.modernTheme!.controlRadius,
          ),
        ),
        child: driver == '115 Open' || driver == '123 Open'
            ? FittedBox(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    driver.substring(0, 3),
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ),
              )
            : Icon(icon, color: colors.onPrimaryContainer, size: 22),
      ),
    );
  }
}

class _AccountStatus extends StatelessWidget {
  const _AccountStatus(this.account, {this.testing = false});

  final StorageAccount account;
  final bool testing;

  @override
  Widget build(BuildContext context) {
    final colors = context.colorScheme;
    final error = account.statusMessage;
    final (label, icon, color) = switch (account.status) {
      _ when testing => ('Testing…'.tl, Icons.sync, colors.primary),
      _ when error != null => (error.tl, Icons.error_outline, colors.error),
      StorageAuthorizationStatus.valid => (
        'Connected'.tl,
        Icons.check_circle_outline,
        colors.primary,
      ),
      StorageAuthorizationStatus.invalid => (
        'Authorization invalid'.tl,
        Icons.error_outline,
        colors.error,
      ),
      StorageAuthorizationStatus.unknown => (
        'Connection not verified'.tl,
        Icons.help_outline,
        colors.onSurfaceVariant,
      ),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 16),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            label,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

typedef _AccountDraft = ({
  StorageAccount account,
  bool testAfterSave,
  bool renameOnly,
});

Future<StorageAccount?> showStorageAccountEditor(
  BuildContext context, {
  StorageAccount? initial,
  RemoteStorageAccounts? accounts,
  bool useRootNavigator = true,
}) async {
  final storage = accounts ?? RemoteStorageAccounts.instance;
  final page = initial == null
      ? _StorageProviderPage(accounts: storage)
      : _StorageAccountPage(
          initial: initial,
          accounts: storage,
          driver: initial.backend == StorageBackend.webdav
              ? 'WebDAV'
              : initial.driver == 'QuarkOpen'
              ? 'Quark'
              : initial.driver,
        );
  final result = useRootNavigator
      ? await Navigator.of(
          context,
          rootNavigator: true,
        ).push<_AccountDraft>(AppPageRoute(builder: (_) => page))
      : await context.to<_AccountDraft>(() => page, animatePreviousPage: false);
  if (result == null) return null;
  var candidate = result.account;
  late StorageAccount saved;
  try {
    if (initial != null &&
        initial.backend == StorageBackend.openlist &&
        const {
          'BaiduNetdisk',
          '115 Open',
          '123 Open',
          'Onedrive',
          'GoogleDrive',
        }.contains(initial.driver)) {
      final current = storage.account(initial.id);
      if (current == null ||
          current.driver != initial.driver ||
          (!result.renameOnly &&
              !syncValuesEqual(initial.authorization, current.authorization))) {
        throw const RemoteStorageException(
          'Storage account changed',
          code: 'cancelled',
        );
      }
      if (result.renameOnly) {
        candidate = current.copyWith(
          name: candidate.name,
          clearStatusMessage: result.testAfterSave,
        );
      }
    }
    saved = await storage.save(candidate);
  } on RemoteStorageException catch (error) {
    if (error.code != 'cancelled' && error.code != 'auth_conflict') rethrow;
    if (context.mounted) context.showMessage(message: error.message.tl);
    return null;
  }
  if (!result.testAfterSave || saved.statusMessage != null) return saved;
  final store = storage.storeFor(saved.id);
  try {
    await store.test();
    saved = saved.copyWith(
      status: StorageAuthorizationStatus.valid,
      clearStatusMessage: true,
    );
  } on RemoteStorageException catch (error) {
    saved = saved.copyWith(
      status: error.isAuthorizationFailure
          ? StorageAuthorizationStatus.invalid
          : StorageAuthorizationStatus.unknown,
      statusMessage: error.message,
    );
  } finally {
    storage.release(store);
  }
  await storage.updateStatus(saved);
  return storage.account(saved.id) ?? saved;
}

class StorageAccountsPage extends StatefulWidget {
  StorageAccountsPage({
    super.key,
    RemoteStorageAccounts? accounts,
    this.selectPurposeOnAdd = false,
    this.onPurposeSelected,
    this.title,
  }) : accounts = accounts ?? RemoteStorageAccounts.instance;
  final RemoteStorageAccounts accounts;
  final bool selectPurposeOnAdd;
  final Future<void> Function(StorageAccount, StorageAccountPurpose)?
  onPurposeSelected;
  final Widget? title;
  @override
  State<StorageAccountsPage> createState() => _StorageAccountsPageState();
}

class _StorageAccountsPageState extends State<StorageAccountsPage> {
  final _testingIds = <String>{};

  List<RemoteLibrary> _libraryReferences(String accountId) => widget
      .accounts
      .libraries
      .where((library) => library.accountId == accountId)
      .toList();

  List<String> _locationReferences(String accountId) => [
    for (final (key, title) in const [
      ('syncRemoteLocation', 'App Data Sync'),
      ('backupRemoteLocation', 'Comic Archive Backup'),
    ])
      if (appdata.settings[key] is Map &&
          appdata.settings[key]['accountId'] == accountId)
        title.tl,
  ];

  String _usage(StorageAccount account) {
    final libraries = _libraryReferences(account.id);
    final uses = <String>[
      if (libraries.isNotEmpty)
        '@count comic libraries'.tlParams({'count': libraries.length}),
      ..._locationReferences(account.id),
    ];
    return uses.isEmpty ? 'Not in use'.tl : uses.join(' · ');
  }

  Future<bool> _showReferencedLibraries(String accountId) async {
    final libraries = _libraryReferences(accountId);
    if (libraries.isEmpty) return false;
    await showDialog<void>(
      context: context,
      builder: (context) => ContentDialog(
        title: 'Cloud Comic Libraries'.tl,
        content: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(
            [
              'These cloud comic libraries use this account.'.tl,
              [for (final library in libraries) '• ${library.name}'].join('\n'),
              'Delete or rebind these libraries in Cloud Comic Libraries before deleting this account.'
                  .tl,
            ].join('\n\n'),
          ),
        ),
        actions: [
          FilledButton(
            style: actionButtonStyle,
            onPressed: context.pop,
            child: Text('OK'.tl),
          ),
        ],
      ),
    );
    return true;
  }

  Future<void> _remove(StorageAccount account) async {
    if (await _showReferencedLibraries(account.id) || !mounted) return;
    final uses = _locationReferences(account.id);
    await showConfirmDialog(
      context: context,
      title: 'Delete'.tl,
      content: [
        account.name,
        if (uses.isNotEmpty) ...[
          'The following configurations will also be cleared.'.tl,
          [for (final use in uses) '• $use'].join('\n'),
        ],
      ].join('\n\n'),
      confirmText: 'Delete',
      btnColor: context.colorScheme.error,
      onConfirm: () async {
        if (!mounted || await _showReferencedLibraries(account.id)) return;
        await widget.accounts.remove(account.id);
        if (mounted) setState(() {});
      },
    );
  }

  Future<void> _test(StorageAccount account) async {
    if (_testingIds.contains(account.id)) return;
    setState(() => _testingIds.add(account.id));
    final accounts = widget.accounts;
    RemoteFileStore? store;
    try {
      StorageAccount result;
      try {
        store = accounts.storeFor(account.id);
        await store.test();
        result = account.copyWith(
          status: StorageAuthorizationStatus.valid,
          clearStatusMessage: true,
        );
      } on RemoteStorageException catch (error) {
        result = account.copyWith(
          status: error.isAuthorizationFailure
              ? StorageAuthorizationStatus.invalid
              : StorageAuthorizationStatus.unknown,
          statusMessage: error.message,
        );
      }
      await accounts.updateStatus(result);
    } finally {
      if (store != null) accounts.release(store);
      if (mounted) setState(() => _testingIds.remove(account.id));
    }
  }

  Future<void> _edit([StorageAccount? initial]) async {
    final saved = await showStorageAccountEditor(
      context,
      initial: initial,
      accounts: widget.accounts,
      useRootNavigator: false,
    );
    if (mounted) setState(() {});
    if (!mounted ||
        initial != null ||
        saved == null ||
        saved.status != StorageAuthorizationStatus.valid ||
        (!widget.selectPurposeOnAdd && widget.onPurposeSelected == null)) {
      return;
    }
    final purpose = await showDialog<StorageAccountPurpose>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('Use this account for'.tl),
        children: [
          for (final (value, label, icon, detail) in [
            (
              StorageAccountPurpose.library,
              'Cloud Comic Libraries',
              Icons.collections_bookmark_outlined,
              'Read comic images directly from cloud folders.',
            ),
            (
              StorageAccountPurpose.sync,
              'App Data Sync',
              Icons.cloud_sync_outlined,
              'Sync settings, favorites and reading records; comic images are excluded.',
            ),
            (
              StorageAccountPurpose.archive,
              'Comic Archive Backup',
              Icons.archive_outlined,
              'Back up and restore CBZ comic files.',
            ),
          ])
            if (context.modernTheme != null)
              ListTile(
                leading: Icon(icon, color: context.colorScheme.primary),
                title: Text(label.tl),
                subtitle: Text(detail.tl),
                trailing: const Icon(Icons.arrow_right),
                onTap: () => Navigator.pop(context, value),
              )
            else
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, value),
                child: Text(label.tl),
              ),
        ],
      ),
    );
    if (!mounted || purpose == null) return;
    final onSelected = widget.onPurposeSelected;
    if (onSelected == null) {
      Navigator.pop(context, (saved, purpose));
    } else {
      await onSelected(saved, purpose);
      if (mounted) setState(() {});
    }
  }

  Widget _accountCard(StorageAccount account) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final testing = _testingIds.contains(account.id);
    final driver = account.backend == StorageBackend.webdav
        ? 'WebDAV'
        : account.driver == 'QuarkOpen'
        ? 'Quark'
        : account.driver;
    return Card(
      key: ValueKey(account.id),
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 8,
            ),
            leading: _ProviderIcon(driver),
            title: Text(account.name, style: theme.textTheme.titleMedium),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (account.name != driver.tl) Text(driver.tl),
                const SizedBox(height: 4),
                _AccountStatus(account, testing: testing),
              ],
            ),
            trailing: const Icon(Icons.arrow_right),
            onTap: testing ? null : () => _edit(account),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              _usage(account),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
          const Divider(indent: 16, endIndent: 16, height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      icon: testing
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh, size: 18),
                      label: Text(
                        (testing ? 'Testing…' : 'Test connection').tl,
                      ),
                      onPressed: testing ? null : () => _test(account),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: 'Delete'.tl,
                  icon: const Icon(Icons.delete_outline),
                  color: colors.error,
                  onPressed: testing ? null : () => _remove(account),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _accountList(List<StorageAccount> accounts) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final add = FilledButton.icon(
      onPressed: _edit,
      icon: const Icon(Icons.add),
      label: Text('Add Cloud Storage Account'.tl),
    );
    return SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: accounts.length + 1,
            itemBuilder: (context, index) {
              if (index > 0) return _accountCard(accounts[index - 1]);
              if (accounts.isNotEmpty) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: OverflowBar(
                    alignment: MainAxisAlignment.spaceBetween,
                    spacing: 12,
                    overflowSpacing: 8,
                    children: [
                      Text(
                        '@count accounts'.tlParams({'count': accounts.length}),
                        style: theme.textTheme.titleMedium,
                      ),
                      add,
                    ],
                  ),
                );
              }
              return Card(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 32,
                  ),
                  child: Column(
                    children: [
                      CircleAvatar(
                        radius: 30,
                        backgroundColor: colors.primaryContainer,
                        child: Icon(
                          Icons.cloud_outlined,
                          size: 30,
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'No cloud storage accounts'.tl,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 360),
                        child: Text(
                          'Add an account to browse cloud comics, sync app data or back up archives.'
                              .tl,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),
                      add,
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final modern = context.modernTheme != null;
    return Scaffold(
      appBar: Appbar(title: widget.title ?? Text('Cloud Storage Accounts'.tl)),
      floatingActionButton: modern
          ? null
          : FloatingActionButton(
              tooltip: 'Add Cloud Storage Account'.tl,
              heroTag: 'storage_accounts_fab',
              onPressed: _edit,
              child: const Icon(Icons.add),
            ),
      body: ListenableBuilder(
        listenable: widget.accounts,
        builder: (context, _) {
          final accounts = widget.accounts.accounts;
          if (modern) return _accountList(accounts);
          return accounts.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.cloud_outlined,
                          size: 40,
                          color: colors.onSurfaceVariant,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'No cloud storage accounts'.tl,
                          textAlign: TextAlign.center,
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Add an account to browse cloud comics, sync app data or back up archives.'
                              .tl,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 96),
                  itemCount: accounts.length,
                  itemBuilder: (context, index) {
                    final account = accounts[index];
                    final testing = _testingIds.contains(account.id);
                    final hasError =
                        account.statusMessage != null ||
                        account.status == StorageAuthorizationStatus.invalid;
                    return ListTile(
                      title: Text(account.name),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            account.statusMessage?.tl ??
                                '${account.driver.tl} · ${switch (account.status) {
                                  StorageAuthorizationStatus.valid => 'Connected'.tl,
                                  StorageAuthorizationStatus.invalid => 'Authorization invalid'.tl,
                                  StorageAuthorizationStatus.unknown => 'Connection not verified'.tl,
                                }}',
                            style: hasError
                                ? TextStyle(color: colors.error)
                                : null,
                          ),
                          Text(_usage(account)),
                        ],
                      ),
                      trailing: IconButton(
                        tooltip: 'Delete'.tl,
                        icon: const Icon(Icons.delete_outline),
                        onPressed: testing ? null : () => _remove(account),
                      ),
                      leading: IconButton(
                        icon: testing
                            ? const SizedBox.square(
                                dimension: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh),
                        tooltip: (testing ? 'Testing…' : 'Test connection').tl,
                        onPressed: testing ? null : () => _test(account),
                      ),
                      onTap: testing ? null : () => _edit(account),
                    );
                  },
                );
        },
      ),
    );
  }
}

class _StorageProviderPage extends StatelessWidget {
  const _StorageProviderPage({required this.accounts});

  final RemoteStorageAccounts accounts;

  Widget _provider(BuildContext context, String driver, {bool modern = false}) {
    final tile = ListTile(
      leading: modern ? _ProviderIcon(driver) : null,
      title: Text(driver.tl),
      minTileHeight: modern ? 76 : null,
      subtitle: !modern
          ? null
          : Text(switch (driver) {
              'WebDAV' => ['URL', 'Username'.tl, 'Password'.tl].join(' · '),
              'GoogleDrive' => ['Client ID'.tl, 'Client Secret'.tl].join(' · '),
              _ => 'Log in and authorize'.tl,
            }),
      trailing: const Icon(Icons.arrow_right),
      onTap: () async {
        final result = await context.to<_AccountDraft>(
          () => _StorageAccountPage(accounts: accounts, driver: driver),
          animatePreviousPage: false,
        );
        if (context.mounted && result != null) Navigator.pop(context, result);
      },
    );
    if (!modern) return tile;
    return ModernPress(
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: tile,
      ),
    );
  }

  Widget _providers(BuildContext context) {
    final theme = Theme.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'Choose a provider'.tl,
              style: theme.textTheme.titleMedium,
            ),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, box) {
              final wide =
                  box.maxWidth >= 580 &&
                  MediaQuery.textScalerOf(context).scale(15) <= 19;
              final width = wide ? (box.maxWidth - 12) / 2 : box.maxWidth;
              return Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final driver in openListSupportedDrivers)
                    SizedBox(
                      width: width,
                      child: _provider(context, driver, modern: true),
                    ),
                  SizedBox(
                    width: box.maxWidth,
                    child: _provider(context, 'WebDAV', modern: true),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: Appbar(title: Text('Add Cloud Storage Account'.tl)),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: context.modernTheme == null ? 640 : 760,
          ),
          child: context.modernTheme != null
              ? _providers(context)
              : ListView(
                  children: [
                    for (final driver in [
                      ...openListSupportedDrivers,
                      'WebDAV',
                    ])
                      _provider(context, driver),
                  ],
                ),
        ),
      ),
    ),
  );
}

class _StorageAccountPage extends StatefulWidget {
  const _StorageAccountPage({
    this.initial,
    required this.accounts,
    required this.driver,
  });
  final StorageAccount? initial;
  final RemoteStorageAccounts accounts;
  final String driver;
  @override
  State<_StorageAccountPage> createState() => _StorageAccountPageState();
}

class _StorageAccountPageState extends State<_StorageAccountPage> {
  late final TextEditingController _name = TextEditingController(
    text: widget.initial?.name,
  );
  late Map<String, dynamic> _authorization =
      widget.initial?.driver == 'QuarkOpen'
      ? {
          'root_folder_id':
              widget.initial?.authorization['root_folder_id'] ?? '0',
        }
      : {...?widget.initial?.authorization};
  late final TextEditingController _url = TextEditingController(
    text: widget.initial?.authorization['url'] as String?,
  );
  late final TextEditingController _user = TextEditingController(
    text: widget.initial?.authorization['user'] as String?,
  );
  late final TextEditingController _password = TextEditingController(
    text: widget.initial?.authorization['password'] as String?,
  );
  late final TextEditingController _accessToken = TextEditingController(
    text: _tokenValue('access_token', 'AccessToken'),
  );
  late final Map<String, dynamic> _googleCredentials =
      _isGoogleDrive && _authorization['use_online_api'] == false
      ? normalizeOpenListAuthorization(_authorization, driver: _driver)
      : const {};
  late final TextEditingController _clientId = TextEditingController(
    text: _googleCredentials['client_id'] as String?,
  );
  late final TextEditingController _clientSecret = TextEditingController(
    text: _googleCredentials['client_secret'] as String?,
  );
  late final TextEditingController _refreshToken = TextEditingController(
    text: _tokenValue('refresh_token', 'RefreshToken'),
  );
  late final TextEditingController _cookie = TextEditingController(
    text: widget.initial?.authorization['cookie'] as String?,
  );
  String get _driver => widget.driver;
  bool get _isGoogleDrive => _driver == 'GoogleDrive';
  bool get _hasProviderLogin =>
      _driver == 'Quark' || openListLoginDrivers.containsKey(_driver);
  bool get _autoSaveAfterLogin =>
      _isGoogleDrive || (widget.initial == null && _hasProviderLogin);
  bool get _canRenameGoogleDrive =>
      _isGoogleDrive &&
      widget.initial != null &&
      _clientId.text.trim() ==
          (_googleCredentials['client_id'] as String? ?? '').trim() &&
      _clientSecret.text.trim() ==
          (_googleCredentials['client_secret'] as String? ?? '').trim();
  bool get _unchangedTokens {
    if (_isGoogleDrive) return _canRenameGoogleDrive;
    if (!const {
      'BaiduNetdisk',
      '115 Open',
      '123 Open',
      'Onedrive',
    }.contains(_driver)) {
      return false;
    }
    final refresh = _tokenValue('refresh_token', 'RefreshToken').trim();
    final access = _tokenValue('access_token', 'AccessToken').trim();
    return !_reauthorized &&
        _refreshToken.text.trim() == refresh &&
        (_driver != '115 Open' || _accessToken.text.trim() == access);
  }

  String? _error;
  String? _urlError;
  bool _loggingIn = false;
  bool _reauthorized = false;
  bool _testingConnection = false;
  CancelToken? _googleLogin;
  final _visibleSecrets = <TextEditingController>{};

  InputDecoration _fieldDecoration(String label, {Widget? suffixIcon}) =>
      InputDecoration(
        labelText: label.tl,
        isDense: true,
        border: context.modernTheme == null
            ? OutlineInputBorder(borderRadius: BorderRadius.circular(10))
            : null,
        prefixIcon: context.modernTheme == null
            ? null
            : Icon(switch (label) {
                'Name' => Icons.badge_outlined,
                'URL' => Icons.link,
                'Username' => Icons.person_outline,
                'Client ID' => Icons.apps_outlined,
                'Password' => Icons.lock_outline,
                _ => Icons.key_outlined,
              }, size: 20),
        suffixIcon: suffixIcon,
      );

  Widget _secretField(
    TextEditingController controller,
    String label, {
    bool readOnly = false,
    ValueChanged<String>? onChanged,
  }) {
    final visible = _visibleSecrets.contains(controller);
    return TextField(
      controller: controller,
      readOnly: readOnly,
      onChanged: onChanged,
      obscureText: !visible,
      autocorrect: false,
      enableSuggestions: false,
      decoration: _fieldDecoration(
        label,
        suffixIcon: IconButton(
          tooltip: (visible ? 'Hide' : 'Show').tl,
          icon: Icon(visible ? Icons.visibility_off : Icons.visibility),
          onPressed: () => setState(() {
            if (visible) {
              _visibleSecrets.remove(controller);
            } else {
              _visibleSecrets.add(controller);
            }
          }),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _googleLogin?.cancel();
    _name.dispose();
    _url.dispose();
    _user.dispose();
    _password.dispose();
    _accessToken.dispose();
    _clientId.dispose();
    _clientSecret.dispose();
    _refreshToken.dispose();
    _cookie.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final webdav = _driver == 'WebDAV';
    final quark = _driver == 'Quark';
    final modern = context.modernTheme != null;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final name = TextField(
      controller: _name,
      readOnly: (_isGoogleDrive && _loggingIn) || _testingConnection,
      decoration: _fieldDecoration('Name').copyWith(
        helperText: modern ? 'Leave blank to use the provider name.'.tl : null,
        helperMaxLines: modern ? 3 : null,
      ),
    );
    final login = _isGoogleDrive ? _loginGoogleDrive : _login;
    final fields = <Widget>[
      if (webdav) ...[
        TextField(
          controller: _url,
          readOnly: _testingConnection,
          decoration: _fieldDecoration('URL').copyWith(errorText: _urlError),
          onChanged: (_) {
            if (_urlError != null) setState(() => _urlError = null);
          },
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _user,
          readOnly: _testingConnection,
          decoration: _fieldDecoration('Username'),
        ),
        const SizedBox(height: 16),
        _secretField(_password, 'Password', readOnly: _testingConnection),
      ] else ...[
        if (_isGoogleDrive) ...[
          TextField(
            controller: _clientId,
            readOnly: _loggingIn,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {}),
            decoration: _fieldDecoration('Client ID'),
          ),
          const SizedBox(height: 16),
          _secretField(
            _clientSecret,
            'Client Secret',
            readOnly: _loggingIn,
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (_hasProviderLogin) ...[
          if (!modern || _isGoogleDrive) const SizedBox(height: 16),
          if (modern && _autoSaveAfterLogin && _googleLogin == null) ...[
            Text(
              'Signing in saves this account and tests the connection.'.tl,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (_googleLogin != null) ...[
            Text(
              'Finish Google authorization in the browser, then return here.'
                  .tl,
            ),
            TextButton(
              onPressed: () => _googleLogin?.cancel(),
              child: Text('Cancel'.tl),
            ),
          ] else if (modern && _autoSaveAfterLogin)
            FilledButton.icon(
              onPressed: _loggingIn ? null : login,
              icon: const Icon(Icons.login, size: 20),
              label: Text('Log in and authorize'.tl),
            )
          else
            OutlinedButton.icon(
              style: modern ? null : actionButtonStyle,
              onPressed: _loggingIn ? null : login,
              icon: const Icon(Icons.login),
              label: Text('Log in and authorize'.tl),
            ),
          if (!modern || !_autoSaveAfterLogin) const SizedBox(height: 16),
        ],
        if (!_autoSaveAfterLogin) ...[
          if (quark)
            _secretField(_cookie, 'Cookie')
          else ...[
            if (_driver == '115 Open') ...[
              _secretField(_accessToken, 'Access Token'),
              const SizedBox(height: 16),
            ],
            _secretField(
              _refreshToken,
              'Refresh Token',
              onChanged: _driver == '115 Open'
                  ? null
                  : (_) => _accessToken.clear(),
            ),
          ],
        ],
      ],
    ];
    return Scaffold(
      appBar: Appbar(
        title: Text(
          (widget.initial == null
                  ? 'Add @provider Account'
                  : 'Edit @provider Account')
              .tlParams({'provider': _driver.tl}),
        ),
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (modern) ...[
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                _ProviderIcon(_driver),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Text(
                                    _driver.tl,
                                    style: theme.textTheme.titleMedium,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 18),
                            name,
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Semantics(
                              header: true,
                              child: Text(
                                (webdav
                                        ? 'Server and credentials'
                                        : 'Authorization')
                                    .tl,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            const SizedBox(height: 16),
                            ...fields,
                          ],
                        ),
                      ),
                    ),
                  ] else ...[
                    name,
                    const SizedBox(height: 16),
                    ...fields,
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 16),
                    if (modern)
                      Semantics(
                        liveRegion: true,
                        child: ListTile(
                          tileColor: colors.errorContainer,
                          leading: Icon(
                            Icons.error_outline,
                            color: colors.onErrorContainer,
                          ),
                          title: Text(
                            _error!.tl,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onErrorContainer,
                            ),
                          ),
                        ),
                      )
                    else
                      Text(
                        _error!.tl,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                  ],
                  if (!_autoSaveAfterLogin || _canRenameGoogleDrive) ...[
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        style: modern ? null : actionButtonStyle,
                        onPressed: _loggingIn || _testingConnection
                            ? null
                            : _save,
                        child: ButtonLoadingContent(
                          isLoading: _testingConnection,
                          child: Text(
                            (_isGoogleDrive
                                    ? 'Save'
                                    : 'Save and test connection')
                                .tl,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _save({String? refreshToken}) async {
    if (_testingConnection) return;
    final webdav = _driver == 'WebDAV';
    final quark = _driver == 'Quark';
    try {
      final name = _validatedName();
      final initial = widget.initial;
      if (initial != null && refreshToken == null && _unchangedTokens) {
        Navigator.pop(context, (
          account: initial.copyWith(name: name),
          renameOnly: true,
          testAfterSave: !_isGoogleDrive,
        ));
        return;
      }
      final url = _url.text.trim();
      if (webdav) {
        final uri = Uri.tryParse(url);
        if (uri == null ||
            (!uri.isScheme('http') && !uri.isScheme('https')) ||
            uri.host.isEmpty ||
            uri.port < 1 ||
            uri.port > 65535 ||
            RegExp(r'\s').hasMatch(url)) {
          setState(() {
            _error = null;
            _urlError = 'Enter a valid HTTP or HTTPS URL.'.tl;
          });
          return;
        }
      }
      if (quark) {
        if (_cookie.text.trim().isEmpty) {
          throw const FormatException('Cookie is required');
        }
      } else if (!webdav && !_isGoogleDrive) {
        final clientId =
            _authorization['ClientID'] ?? _authorization['client_id'];
        final clientSecret =
            _authorization['ClientSecret'] ?? _authorization['client_secret'];
        final uses123ClientCredentials =
            _driver == '123 Open' &&
            clientId is String &&
            clientId.isNotEmpty &&
            clientSecret is String &&
            clientSecret.isNotEmpty;
        if (_refreshToken.text.trim().isEmpty && !uses123ClientCredentials) {
          throw const FormatException('Refresh Token is required');
        }
        if (_driver == '115 Open' && _accessToken.text.trim().isEmpty) {
          throw const FormatException('Access Token is required');
        }
      }
      final auth = webdav
          ? <String, dynamic>{
              'url': url,
              'user': _user.text.trim(),
              'password': _password.text,
            }
          : buildOpenListAuthorization(
              driver: _driver,
              accessToken: _accessToken.text,
              refreshToken: refreshToken ?? _refreshToken.text,
              clientId: _isGoogleDrive ? _clientId.text : '',
              clientSecret: _isGoogleDrive ? _clientSecret.text : '',
              cookie: _cookie.text,
              authorization: _authorization,
            );
      var candidate = StorageAccount(
        id: widget.initial?.id ?? '',
        backend: webdav ? StorageBackend.webdav : StorageBackend.openlist,
        driver: webdav ? widget.initial?.driver ?? 'webdav' : _driver,
        name: name,
        oauthCallbackUrl: widget.initial?.oauthCallbackUrl ?? '',
        authorization: auth,
      );
      final testInEditor = webdav && widget.initial != null;
      if (testInEditor) {
        setState(() {
          _error = null;
          _testingConnection = true;
        });
        // 测试草稿时不更新已保存账号的连接状态。
        final store = WebDavFileStore(candidate);
        try {
          await store.test();
          candidate = candidate.copyWith(
            status: StorageAuthorizationStatus.valid,
          );
        } catch (error) {
          if (mounted) {
            setState(() {
              _error = error is RemoteStorageException
                  ? error.message
                  : 'Connection test failed.';
            });
          }
          return;
        } finally {
          store.close();
          if (mounted) setState(() => _testingConnection = false);
        }
      }
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      Navigator.pop(context, (
        account: candidate,
        testAfterSave: !testInEditor,
        renameOnly: false,
      ));
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    }
  }

  String _validatedName() {
    final name = _name.text.trim().isEmpty ? _driver.tl : _name.text.trim();
    if (widget.accounts.isNameInUse(name, excludingId: widget.initial?.id)) {
      throw const FormatException('An account with this name already exists.');
    }
    return name;
  }

  Future<void> _loginGoogleDrive() async {
    try {
      _validatedName();
      final clientId = _clientId.text.trim();
      final clientSecret = _clientSecret.text.trim();
      if (clientId.isEmpty || clientSecret.isEmpty) {
        throw const FormatException('Client ID and Client Secret are required');
      }
      final callback = googleDriveCallbackUri(
        widget.initial?.oauthCallbackUrl ?? '',
      );
      final cancelToken = callback == googleDriveDefaultCallback
          ? null
          : CancelToken();
      setState(() {
        _error = null;
        _loggingIn = true;
        _googleLogin = cancelToken;
      });
      final String? refreshToken;
      if (cancelToken == null) {
        final authorization = await showOpenListLogin(
          context,
          driver: _driver,
          clientId: clientId,
          clientSecret: clientSecret,
        );
        refreshToken = authorization?['refresh_token'] as String?;
      } else {
        refreshToken = await authorizeGoogleDrive(
          callback: callback,
          clientId: clientId,
          clientSecret: clientSecret,
          cancelToken: cancelToken,
        );
      }
      if (mounted &&
          cancelToken?.isCancelled != true &&
          refreshToken != null &&
          ModalRoute.of(context)?.isCurrent == true) {
        await _save(refreshToken: refreshToken);
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on PlatformException {
      if (mounted) {
        setState(
          () => _error = _googleLogin == null
              ? 'Unable to start authorization'
              : 'Unable to open the browser.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _googleLogin = null;
          _loggingIn = false;
        });
      }
    }
  }

  Future<void> _login() async {
    if (_autoSaveAfterLogin) {
      final name = _name.text.trim().isEmpty ? _driver.tl : _name.text.trim();
      if (widget.accounts.isNameInUse(name)) {
        setState(() => _error = 'An account with this name already exists.'.tl);
        return;
      }
    }
    setState(() {
      _loggingIn = true;
      _error = null;
    });
    try {
      final authorization = _driver == 'Quark'
          ? await showQuarkLogin(context)
          : await showOpenListLogin(context, driver: _driver);
      if (mounted && authorization != null) {
        final combined = {..._authorization, ...authorization};
        if (_driver == '123 Open' || _driver == 'BaiduNetdisk') {
          // 回调省略访问令牌时不能从编辑前的账号补齐。
          combined
            ..remove('access_token')
            ..remove('AccessToken')
            ..remove('RefreshToken')
            ..remove('refresh_token');
          combined.addAll(authorization);
        }
        _applyAuthorization(combined);
        if (_autoSaveAfterLogin) await _save();
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is FormatException ? error.message : '$error',
        );
      }
    } finally {
      if (mounted) setState(() => _loggingIn = false);
    }
  }

  void _applyAuthorization(Map<String, dynamic> authorization) {
    setState(() {
      _reauthorized = true;
      _authorization = authorization;
      _cookie.text = authorization['cookie'] as String? ?? '';
      _accessToken.text =
          authorization['access_token'] as String? ??
          authorization['AccessToken'] as String? ??
          '';
      _refreshToken.text =
          authorization['refresh_token'] as String? ??
          authorization['RefreshToken'] as String? ??
          '';
      _error = null;
    });
  }

  String _tokenValue(String primary, String alternate) =>
      widget.initial?.authorization[primary] as String? ??
      widget.initial?.authorization[alternate] as String? ??
      '';
}
