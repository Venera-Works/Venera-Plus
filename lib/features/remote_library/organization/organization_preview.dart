part of 'organization_page.dart';

class _MetadataPreview extends StatelessWidget {
  const _MetadataPreview(this.change);

  final OrganizationChange change;

  @override
  Widget build(BuildContext context) {
    final values = jsonDecode(change.content!) as Map<String, dynamic>;
    final author = values['author'] as String;
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          [
            values['title'] as String,
            if (author.isNotEmpty) author,
          ].join(' · '),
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
  });

  final AiProfile profile;
  final Map<String, List<String>> names;
  final Map<String, String> directories;
  final bool noUncertain;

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
                                    '${profile.name} · ${profile.baseUrl.host} · ${profile.model}',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    'Only the checked names, temporary IDs and comic types will be sent. No images, account details or download links are shared. Requests may incur charges.'
                                        .tl,
                                  ),
                                  if (widget.noUncertain) ...[
                                    const SizedBox(height: 8),
                                    Text(
                                      'No uncertain titles found. Choose specific works below or continue with local rules.'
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
                                    Text('No matching works.'.tl),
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
                              '@count works · about @batches AI requests'
                                  .tlParams({
                                    'count': _selected.length,
                                    'batches': batches,
                                  }),
                            ),
                            if (hidden > 0)
                              Text(
                                '@count selected works are hidden and will also be sent.'
                                    .tlParams({'count': hidden}),
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: context.colorScheme.primary,
                                    ),
                              ),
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
  });

  final RemoteLibrary library;
  final String? directory;
  final String summary;
  final bool writable;
  final List<OrganizationChange> changes;
  final List<OrganizationBook> before;
  final List<OrganizationBook> after;
  final List<String> folders;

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

  Widget _operations() => ListView.builder(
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
      final change = changes[index - folders.length];
      final source = change.source;
      return PanelListItem(
        index: index,
        count: changes.length + folders.length,
        child: ListTile(
          leading: Icon(
            source == null
                ? Icons.note_add_outlined
                : Icons.drive_file_move_outline,
          ),
          title: Text(
            source == null ? 'Create metadata'.tl : 'Move or rename'.tl,
          ),
          subtitle: source == null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(change.destination),
                    _MetadataPreview(change),
                  ],
                )
              : SelectableText('${source.path}\n→ ${change.destination}'),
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
    for (final change in changes) {
      final path = change.source?.path;
      final target = change.destination;
      if (path == null) {
        metadata++;
      } else if (path.substring(0, path.lastIndexOf('/')) ==
          target.substring(0, target.lastIndexOf('/'))) {
        renames++;
      } else {
        moves++;
      }
    }
    final account = RemoteStorageAccounts.instance.account(library.accountId);
    final scope = directory ?? library.directories.join('\n');
    final details = [
      if (account != null && account.name != library.name) account.name,
      library.name,
      scope,
      summary,
      'Move @move files between folders · Rename @rename in place · Create @create metadata files'
          .tlParams({'move': moves, 'rename': renames, 'create': metadata}),
      'Existing files will not be overwritten.'.tl,
    ].join('\n');
    final tabs = [
      Tab(text: 'Changes'.tl),
      Tab(text: 'Before'.tl),
      Tab(text: 'After'.tl),
    ];
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: Appbar(
          title: Text(writable ? 'Simulation result'.tl : 'Preview only'.tl),
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(
                children: [
                  ModernPanel(
                    child: SizedBox(
                      width: double.infinity,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: context.height * .25,
                        ),
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                          child: SelectableText(details),
                        ),
                      ),
                    ),
                  ),
                  if (context.modernTheme == null)
                    TabBar(tabs: tabs)
                  else
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                      child: AppTabBar(tabs: tabs),
                    ),
                  Expanded(
                    child: TabBarView(
                      children: [_operations(), _books(before), _books(after)],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Wrap(
                      spacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        TextButton(
                          onPressed: () => context.pop(false),
                          child: Text('Back to plan'.tl),
                        ),
                        if (writable)
                          FilledButton(
                            onPressed: () => showConfirmDialog(
                              context: context,
                              title: 'Apply selected changes?'.tl,
                              content: [
                                details,
                                'This writes to your cloud storage. Avoid editing these files elsewhere until verification finishes. Only batches with file moves alone can be undone.'
                                    .tl,
                              ].join('\n\n'),
                              confirmText: 'Apply changes',
                              onConfirm: () => context.pop(true),
                            ),
                            child: Text('Apply changes'.tl),
                          ),
                      ],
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
