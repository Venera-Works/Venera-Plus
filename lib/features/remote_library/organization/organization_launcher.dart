import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/storage/storage.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_library_engine.dart';
import '../remote_library_settings_page.dart';
import 'organization_page.dart';
import 'organization_plan.dart';
import 'organization_session.dart';

typedef _Target = ({RemoteLibrary library, String? directory});

Future<List<RemoteEntry>> _organizationDirectories(
  RemoteFileStore store,
  String directory,
) async {
  if (directory != '/' &&
      (!directory.endsWith('/') ||
          !validOrganizationPath(
            directory.substring(0, directory.length - 1),
          ))) {
    throw FormatException(
      'Invalid or ambiguous remote path: @path'.tlParams({'path': directory}),
    );
  }
  // 先校验整层名称，再过滤快捷方式，避免遗漏同名冲突。
  final entries = validateOrganizationListing(
    directory,
    await store.listForOrganization(directory),
    includeHiddenDirectories: true,
  );
  return entries
      .where((entry) => entry.isDirectory && !entry.organizationBlocked)
      .toList();
}

Future<void> chooseOrganizationTarget(BuildContext context) async {
  final target = await showPopUpWidget<_Target?>(
    context,
    const _OrganizationTargetPicker(),
  );
  if (target == null || !context.mounted) return;
  // 整理会写入网盘，不能让切换左侧设置分类销毁正在执行的页面。
  await Navigator.of(context, rootNavigator: true).context.to<void>(
    () => RemoteOrganizationPage(
      library: target.library,
      initialDirectory: target.directory,
    ),
  );
}

class _OrganizationTargetPicker extends StatefulWidget {
  const _OrganizationTargetPicker();

  @override
  State<_OrganizationTargetPicker> createState() =>
      _OrganizationTargetPickerState();
}

class _OrganizationTargetPickerState extends State<_OrganizationTargetPicker> {
  final _storage = RemoteStorageAccounts.instance;
  late String? _accountId = _storage.accounts.firstOrNull?.id;
  List<String> _directories = const [];
  bool _adding = false;

  Future<void> _addAccount() async {
    setState(() => _adding = true);
    try {
      final account = await showStorageAccountEditor(context);
      if (mounted && account != null) {
        setState(() {
          _accountId = account.id;
          _directories = const [];
        });
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  void _choose(RemoteLibrary library, [String? directory]) {
    Navigator.of(
      context,
      rootNavigator: true,
    ).pop<_Target>((library: library, directory: directory));
  }

  Widget _library(RemoteLibrary library, [String? directory]) {
    final account = _storage.account(library.accountId);
    final available =
        RemoteLibraryEngines.find(library.sourceKey) != null && account != null;
    return ListTile(
      leading: Icon(
        available
            ? Icons.collections_bookmark_outlined
            : Icons.cloud_off_outlined,
      ),
      title: Text(library.name),
      subtitle: Text(
        [
          account?.name ?? 'Account unavailable'.tl,
          directory ?? library.directories.join('\n'),
          if (account != null && !available)
            'This library is currently unavailable.'.tl,
        ].join('\n'),
      ),
      trailing: const Icon(Icons.arrow_right),
      onTap: available
          ? () => _choose(library, directory)
          : () => showRemoteLibraryEditor(context, initial: library),
    );
  }

  @override
  Widget build(BuildContext context) => PopUpWidgetScaffold(
    title: 'Choose what to organize'.tl,
    body: ListenableBuilder(
      listenable: Listenable.merge([_storage, ComicSourceManager()]),
      builder: (context, _) {
        final libraries = _storage.mountableLibraries;
        final account = _storage.account(_accountId ?? '');
        final directory = _directories.firstOrNull;
        final containing = <_Target>[];
        final nested = <_Target>[];
        if (account != null && directory != null) {
          for (final library in libraries) {
            if (library.accountId != account.id) continue;
            if (library.directories.any(directory.startsWith)) {
              containing.add((library: library, directory: directory));
            } else {
              for (final root in library.directories) {
                if (root.startsWith(directory)) {
                  nested.add((library: library, directory: root));
                }
              }
            }
          }
        }
        final targets = <_Target>[
          if (directory == null)
            for (final library in libraries)
              (library: library, directory: null),
          ...containing,
          ...nested,
        ];
        final style = Theme.of(context).textTheme;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
          children: [
            Text('Cloud storage folder'.tl, style: style.titleMedium),
            const SizedBox(height: 8),
            Text(
              'Choose a folder or an existing library. Folders outside a library can be organized without adding a source.'
                  .tl,
              style: style.bodySmall?.copyWith(
                color: context.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            if (_storage.accounts.isEmpty)
              FilledButton.icon(
                style: context.modernTheme == null ? actionButtonStyle : null,
                icon: const Icon(Icons.add),
                label: Text('Add Cloud Storage Account'.tl),
                onPressed: _adding ? null : _addAccount,
              )
            else
              RemoteLocationFields(
                loadDirectories: _organizationDirectories,
                accountId: account?.id,
                directories: _directories,
                onChanged: (next, directories) => setState(() {
                  _accountId = next?.id;
                  _directories = directories;
                }),
              ),
            if (directory != null) ...[
              const SizedBox(height: 12),
              if (account != null && targets.isEmpty)
                FilledButton.icon(
                  style: context.modernTheme == null ? actionButtonStyle : null,
                  icon: const Icon(Icons.folder_open_outlined),
                  label: Text('Organize this folder'.tl),
                  onPressed: () => _choose(
                    OrganizationFolder(
                      accountId: account.id,
                      name: account.name,
                      directory: directory,
                    ),
                  ),
                ),
              if (nested.isNotEmpty)
                Text(
                  'This folder contains a comic library. Choose the library below or select a more specific folder.'
                      .tl,
                ),
              if (containing.isNotEmpty)
                Text(
                  'Continue in the matching library to keep your favorites and reading progress.'
                      .tl,
                ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(
                  onPressed: () => setState(() => _directories = const []),
                  child: Text('Clear folder selection'.tl),
                ),
              ),
            ],
            if (targets.isNotEmpty) ...[
              const Divider(height: 28),
              Text('Cloud Comic Libraries'.tl, style: style.titleMedium),
              for (final (index, target) in targets.indexed)
                PanelListItem(
                  index: index,
                  count: targets.length,
                  inset: 0,
                  child: _library(target.library, target.directory),
                ),
            ],
          ],
        );
      },
    ),
  );
}
