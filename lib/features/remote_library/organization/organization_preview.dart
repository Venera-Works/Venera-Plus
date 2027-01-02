part of 'organization_page.dart';

class _MetadataPreview extends StatelessWidget {
  const _MetadataPreview(this.change);

  final OrganizationChange change;

  @override
  Widget build(BuildContext context) {
    final values = jsonDecode(change.content!) as Map<String, dynamic>;
    final author = values['author'] as String;
    final tags = (values['tags'] as List).join(' · ');
    final description = (values['description'] as String? ?? '').trim();
    final summaryStyle = Theme.of(context).textTheme.bodySmall;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          [
            values['title'] as String,
            if (author.isNotEmpty) author,
            if (values['bangumiSubjectId'] case final int id)
              '${'Bangumi subject ID'.tl} $id',
          ].join(' · '),
        ),
        if (tags.isNotEmpty)
          Text(
            '${'Tags'.tl} · $tags',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: summaryStyle,
          ),
        if (description.isNotEmpty)
          Text(
            '${'Description'.tl} · $description',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: summaryStyle,
          ),
        TextButton.icon(
          onPressed: () => showDialog<void>(
            context: context,
            builder: (context) => ContentDialog(
              title: 'Metadata file'.tl,
              content: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: SelectableText(
                  '${change.destination}\n\n${const JsonEncoder.withIndent('  ').convert(values)}',
                ),
              ),
            ),
          ),
          icon: const Icon(Icons.data_object, size: 18),
          label: Text('View JSON'.tl),
        ),
      ],
    );
  }
}

/// 用户在模型请求之前逐项核对本次允许发送的名称。
class _AnalysisPage extends StatefulWidget {
  const _AnalysisPage({
    required this.profile,
    required this.names,
    required this.directories,
    required this.noUncertain,
    this.smartLayout = false,
  });

  final AiProfile profile;
  final Map<String, List<String>> names;
  final Map<String, String> directories;
  final bool noUncertain;
  final bool smartLayout;

  @override
  State<_AnalysisPage> createState() => _AnalysisPageState();
}

class _AnalysisPageState extends State<_AnalysisPage> {
  late final _selected = widget.noUncertain
      ? <String>{}
      : widget.names.keys.toSet();
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final profile = widget.profile;
    final rows = widget.names.entries
        .where(
          (row) =>
              _query.isEmpty ||
              widget.directories[row.key]!.toLowerCase().contains(_query) ||
              row.value.any((name) => name.toLowerCase().contains(_query)),
        )
        .toList();
    final batches = (_selected.length / organizationBatchSize).ceil();
    final hidden = _query.isEmpty
        ? 0
        : _selected.length -
              rows.where((row) => _selected.contains(row.key)).length;
    return Scaffold(
      appBar: Appbar(title: Text('Review names for AI'.tl)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: LayoutBuilder(
              builder: (context, size) => Column(
                children: [
                  Expanded(
                    child: SmoothCustomScrollView(
                      slivers: [
                        SliverToBoxAdapter(
                          child: ModernPanel(
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    '${profile.name} · ${profile.model} · ${profile.baseUrl.host}',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleSmall,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    widget.smartLayout
                                        ? 'Smart organization identifies the work, format and volume or episode range for each file. Only checked names are sent to AI and used for grouping.'
                                              .tl
                                        : 'Choose names for AI here. Select file changes in the next step.'
                                              .tl,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Only checked names, temporary IDs and comic types are sent. Full paths, images, account details and download links stay private.'
                                        .tl,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                  if (widget.noUncertain) ...[
                                    const SizedBox(height: 8),
                                    Text(
                                      widget.smartLayout
                                          ? 'No uncertain files found. Select files below or continue with local rules.'
                                                .tl
                                          : 'No uncertain titles found. Choose specific works below or continue with local rules.'
                                                .tl,
                                      style: TextStyle(
                                        color: context.colorScheme.primary,
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 12),
                                  TextField(
                                    textInputAction: TextInputAction.search,
                                    decoration: InputDecoration(
                                      hintText:
                                          'Search file and folder names'.tl,
                                      prefixIcon: const Icon(Icons.search),
                                      border: context.modernTheme == null
                                          ? const OutlineInputBorder()
                                          : null,
                                      isDense: true,
                                    ),
                                    onChanged: (value) => setState(
                                      () => _query = value.trim().toLowerCase(),
                                    ),
                                  ),
                                  Wrap(
                                    children: [
                                      TextButton(
                                        onPressed: rows.isEmpty
                                            ? null
                                            : () => setState(() {
                                                _selected
                                                  ..clear()
                                                  ..addAll(
                                                    rows.map((row) => row.key),
                                                  );
                                              }),
                                        child: Text(
                                          _query.isEmpty
                                              ? 'Select matches'.tl
                                              : 'Select only matches'.tl,
                                        ),
                                      ),
                                      TextButton(
                                        onPressed: _selected.isEmpty
                                            ? null
                                            : () => setState(_selected.clear),
                                        child: Text('Deselect all'.tl),
                                      ),
                                    ],
                                  ),
                                  if (rows.isEmpty)
                                    Text(
                                      widget.smartLayout
                                          ? 'No matching files.'.tl
                                          : 'No matching works.'.tl,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        SliverList.builder(
                          itemCount: rows.length,
                          itemBuilder: (context, index) {
                            final row = rows[index];
                            return PanelListItem(
                              index: index,
                              count: rows.length,
                              child: CheckboxListTile(
                                controlAffinity:
                                    ListTileControlAffinity.leading,
                                value: _selected.contains(row.key),
                                title: Text(row.value.join('\n')),
                                subtitle: Text(
                                  'Folder (full path stays private) · @path'
                                      .tlParams({
                                        'path': widget.directories[row.key]!,
                                      }),
                                ),
                                onChanged: (selected) => setState(() {
                                  if (selected!) {
                                    _selected.add(row.key);
                                  } else {
                                    _selected.remove(row.key);
                                  }
                                }),
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: size.maxHeight / 2),
                    child: SingleChildScrollView(
                      primary: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                        child: Column(
                          children: [
                            Text(
                              (widget.smartLayout
                                      ? '@count files · about @batches AI requests'
                                      : '@count works · about @batches AI requests')
                                  .tlParams({
                                    'count': _selected.length,
                                    'batches': batches,
                                  }),
                              style: Theme.of(context).textTheme.titleSmall,
                              textAlign: TextAlign.center,
                            ),
                            if (_selected.isNotEmpty)
                              Text(
                                'AI requests may incur charges.'.tl,
                                style: Theme.of(context).textTheme.bodySmall,
                                textAlign: TextAlign.center,
                              ),
                            if (hidden > 0)
                              Text(
                                (widget.smartLayout
                                        ? '@count selected files are hidden and will also be sent.'
                                        : '@count selected works are hidden and will also be sent.')
                                    .tlParams({'count': hidden}),
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: context.colorScheme.error,
                                    ),
                              ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 8,
                              alignment: WrapAlignment.center,
                              children: [
                                TextButton(
                                  onPressed: () => context.pop(<String>{}),
                                  child: Text('Use local rules'.tl),
                                ),
                                FilledButton(
                                  onPressed: _selected.isEmpty
                                      ? null
                                      : () => context.pop(_selected),
                                  child: Text('Send and analyze'.tl),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PreviewPage extends StatelessWidget {
  const _PreviewPage({
    required this.library,
    required this.directory,
    required this.summary,
    required this.writable,
    required this.changes,
    required this.before,
    required this.after,
    required this.folders,
    this.report,
  });

  final RemoteLibrary library;
  final String? directory;
  final String summary;
  final bool writable;
  final List<OrganizationChange> changes;
  final List<OrganizationBook> before;
  final List<OrganizationBook> after;
  final List<String> folders;
  final String? report;

  Widget _books(List<OrganizationBook> books) {
    if (books.isEmpty) {
      return Center(child: Text('No comics found in this folder.'.tl));
    }
    return ListView.builder(
      itemCount: books.length,
      itemBuilder: (context, index) {
        final book = books[index];
        final editions = <String, int>{};
        for (final volume in book.volumes) {
          editions.update(
            volume.edition,
            (value) => value + 1,
            ifAbsent: () => 1,
          );
        }
        final paths = [
          for (final volume in book.volumes) volume.id,
          ...book.images,
        ];
        return PanelListItem(
          index: index,
          count: books.length,
          child: ListTile(
            title: Text(book.title),
            subtitle: SelectableText(
              [
                for (final edition in editions.entries)
                  '@title · @count volumes'.tlParams({
                    'title': edition.key.isEmpty ? book.title : edition.key,
                    'count': edition.value,
                  }),
                book.archive ?? book.metadataPath,
              ].join('\n'),
            ),
            trailing: paths.isEmpty
                ? null
                : IconButton(
                    tooltip: 'View all files'.tl,
                    icon: const Icon(Icons.folder_open),
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (context) => ContentDialog(
                        title: book.title,
                        content: SizedBox(
                          height: context.height * .6,
                          width: 480,
                          child: ListView.builder(
                            itemCount: paths.length,
                            itemBuilder: (context, index) => PanelListItem(
                              index: index,
                              count: paths.length,
                              child: ListTile(
                                title: SelectableText(paths[index]),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }

  Widget _operations(
    Set<String> backups,
    Map<String, String> titles,
  ) => ListView.builder(
    itemCount: changes.length + folders.length,
    itemBuilder: (context, index) {
      if (index < folders.length) {
        return PanelListItem(
          index: index,
          count: changes.length + folders.length,
          child: ListTile(
            leading: const Icon(Icons.create_new_folder_outlined),
            title: Text('Create folder'.tl),
            subtitle: SelectableText(folders[index]),
          ),
        );
      }
      final offset = index - folders.length;
      final change = changes[offset];
      final first =
          offset == 0 || changes[offset - 1].groupId != change.groupId;
      final title = first ? titles[change.groupId] : null;
      final source = change.source;
      return PanelListItem(
        index: index,
        count: changes.length + folders.length,
        child: ListTile(
          leading: Icon(
            change.isMetadataBackup
                ? Icons.backup_outlined
                : source == null
                ? Icons.note_add_outlined
                : Icons.drive_file_move_outline,
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title != null)
                Text(
                  title,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    color: context.colorScheme.primary,
                  ),
                ),
              Text(
                change.isMetadataBackup
                    ? 'Back up original metadata'.tl
                    : source != null
                    ? 'Move or rename'.tl
                    : backups.contains(change.groupId)
                    ? 'Create metadata after backup only if the file does not exist'
                          .tl
                    : 'Create metadata'.tl,
              ),
            ],
          ),
          subtitle: source == null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(change.destination),
                    _MetadataPreview(change),
                  ],
                )
              : SelectableText(
                  change.isMetadataBackup
                      ? '${'Original file'.tl} · ${source.path}\n${'Backup'.tl} · ${change.destination}'
                      : '${source.path}\n→ ${change.destination}',
                ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    // 同时改名又换目录的文件只计入跨目录移动。新建目录数由扫描摘要给出。
    var moves = 0;
    var renames = 0;
    var metadata = 0;
    final backups = <String>{};
    final destinations = <String, String>{};
    for (final change in changes) {
      final path = change.source?.path;
      final target = change.destination;
      if (change.isMetadataBackup) {
        backups.add(change.groupId);
        continue;
      }
      destinations[target] = change.groupId;
      if (path == null) {
        metadata++;
      } else if (path.substring(0, path.lastIndexOf('/')) ==
          target.substring(0, target.lastIndexOf('/'))) {
        renames++;
      } else {
        moves++;
      }
    }
    // 以模拟扫描的实际归属标注每组首项，保持清单与执行顺序一致。
    final titles = <String, String>{};
    for (final book in after) {
      final group =
          destinations[book.metadataPath] ??
          destinations[book.archive] ??
          book.volumes
              .map((v) => destinations[v.id])
              .whereType<String>()
              .firstOrNull ??
          book.images
              .map((path) => destinations[path])
              .whereType<String>()
              .firstOrNull;
      if (group != null) titles[group] = book.title;
    }
    final account = RemoteStorageAccounts.instance.account(library.accountId);
    final scope = directory ?? library.directories.join('\n');
    final counts = [
      'Move @move files between folders · Rename @rename in place · Create @create metadata files'
          .tlParams({'move': moves, 'rename': renames, 'create': metadata}),
      if (backups.isNotEmpty)
        'Back up @count metadata files'.tlParams({'count': backups.length}),
    ].join(' · ');
    final details = [
      summary,
      if (account != null && account.name != library.name) account.name,
      library.name,
      scope,
      'Existing files will not be overwritten.'.tl,
    ].join('\n');
    final irreversible = writable && metadata > 0;
    final notice = !writable
        ? 'Preview only. No changes will be written to cloud storage.'.tl
        : backups.isNotEmpty
        ? 'Original metadata is renamed to .bak first. Check the backup if interrupted. Cloud changes cannot be undone.'
              .tl
        : irreversible
        ? 'Confirming writes to cloud storage. Creating metadata prevents undo for this entire batch.'
              .tl
        : 'Confirming writes to cloud storage. Undo requires matching file versions.'
              .tl;
    final noticeColor = irreversible
        ? context.colorScheme.error
        : context.colorScheme.primary;
    final tabs = [
      Tab(text: 'Changes'.tl),
      Tab(text: 'Before'.tl),
      Tab(text: 'After'.tl),
    ];
    final overview = SingleChildScrollView(
      primary: false,
      // 扫描完成后自动进入此页，初始焦点停在摘要，回车不会直接确认写入。
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: ModernPanel(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (report case final text? when text.isNotEmpty) ...[
                  Text(text, style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 4),
                ],
                Text(counts, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                SelectableText(details),
              ],
            ),
          ),
        ),
      ),
    );
    final warning = SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            irreversible ? Icons.warning_amber_rounded : Icons.info_outline,
            color: noticeColor,
            size: 18,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              notice,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: noticeColor),
            ),
          ),
        ],
      ),
    );
    final actions = SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            flex: 2,
            child: TextButton(
              onPressed: () => context.pop(false),
              child: Text('Adjust plan'.tl, textAlign: TextAlign.center),
            ),
          ),
          if (writable) ...[
            const SizedBox(width: 8),
            Flexible(
              flex: 3,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                onPressed: changes.isEmpty
                    ? null
                    : () {
                        final route = ModalRoute.of(context);
                        if (route != null &&
                            route.isCurrent &&
                            route.animation?.isCompleted != false) {
                          context.pop(true);
                        }
                      },
                child: Text(
                  'Confirm @count changes'.tlParams({'count': changes.length}),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ],
        ],
      ),
    );
    final modern = context.modernTheme != null;
    const tabPadding = EdgeInsets.fromLTRB(16, 6, 16, 12);
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: Appbar(
          title: Text(writable ? 'Review changes'.tl : 'Preview only'.tl),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: LayoutBuilder(
                builder: (context, size) {
                  // 底部先留出按钮位置，长提示独立滚动。极短屏幕下按钮本身也能滚动。
                  final tabHeight =
                      kTextTabBarHeight + (modern ? tabPadding.vertical : 0);
                  final available = (size.maxHeight - tabHeight)
                      .clamp(0.0, size.maxHeight)
                      .toDouble();
                  return Column(
                    children: [
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: available * .32),
                        child: overview,
                      ),
                      if (modern)
                        Padding(
                          padding: tabPadding,
                          child: AppTabBar(tabs: tabs),
                        )
                      else
                        TabBar(tabs: tabs),
                      Expanded(
                        child: TabBarView(
                          children: [
                            _operations(backups, titles),
                            _books(before),
                            _books(after),
                          ],
                        ),
                      ),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: available * .45),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(child: warning),
                            ConstrainedBox(
                              constraints: BoxConstraints(
                                maxHeight: available * .32,
                              ),
                              child: actions,
                            ),
                          ],
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
