part of 'organization_page.dart';

/// 这里仅列出当前库配置的目录及其子目录，通用选择器会从账号根目录开始。
class _ScopePage extends StatefulWidget {
  const _ScopePage({required this.library, required this.current});
  final RemoteLibrary library;
  final String? current;

  @override
  State<_ScopePage> createState() => _ScopePageState();
}

class _ScopePageState extends State<_ScopePage> {
  late final _session = OrganizationSession(widget.library);
  final _path = <String>[];
  Future<List<RemoteEntry>>? _listing;
  bool get _standalone => widget.library is OrganizationFolder;

  @override
  void initState() {
    super.initState();
    final current = widget.current;
    if (current != null) {
      final root = widget.library.directories.firstWhere(current.startsWith);
      _path.add(root);
      for (final part in current.substring(root.length).split('/')) {
        if (part.isNotEmpty) _path.add('${_path.last}$part/');
      }
    } else if (_standalone) {
      _path.add(widget.library.directories.single);
    }
    _load();
  }

  @override
  void dispose() {
    _session.dispose();
    super.dispose();
  }

  void _load() {
    _listing = _path.isEmpty ? null : _session.listDirectories(_path.last);
  }

  void _open(String? directory) => setState(() {
    if (directory == null) {
      _path.removeLast();
    } else {
      _path.add(directory);
    }
    _load();
  });

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: Appbar(title: Text('Select Remote Directory'.tl)),
    body: SafeArea(
      child: PageContent(
        maxWidth: 760,
        child: FutureBuilder<List<RemoteEntry>>(
          future: _listing,
          builder: (context, snapshot) {
            final current = _path.lastOrNull;
            final modern = context.modernTheme != null;
            // 仅顶层的“整个漫画库”无需列目录；切换目录时不能沿用上一层的结果。
            final ready =
                current == null ||
                snapshot.connectionState == ConnectionState.done &&
                    snapshot.hasData;
            return Column(
              children: [
                ModernPanel(
                  margin: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                  child: SettingsRows(
                    children: [
                      if (_path.length > (_standalone ? 1 : 0))
                        ListTile(
                          leading: Icon(
                            Icons.arrow_upward,
                            color: modern ? context.colorScheme.primary : null,
                          ),
                          title: Text('Parent directory'.tl),
                          onTap: () => _open(null),
                        ),
                      ListTile(
                        leading: Icon(
                          Icons.folder_open,
                          color: modern ? context.colorScheme.primary : null,
                        ),
                        title: Text(
                          current ?? 'Entire library'.tl,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: FilledButton(
                          style: modern ? null : actionButtonStyle,
                          onPressed: ready
                              ? () => context.pop(current ?? '')
                              : null,
                          child: Text('Select'.tl),
                        ),
                      ),
                    ],
                  ),
                ),
                if (!modern) const Divider(height: 1),
                Expanded(child: _directories(snapshot)),
              ],
            );
          },
        ),
      ),
    ),
  );

  Widget _directories(AsyncSnapshot<List<RemoteEntry>> snapshot) {
    if (_path.isNotEmpty) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator());
      }
      if (snapshot.hasError) {
        return Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Text(_message(snapshot.error!)),
                OutlinedButton.icon(
                  onPressed: () => setState(_load),
                  icon: const Icon(Icons.refresh),
                  label: Text('Retry'.tl),
                ),
              ],
            ),
          ),
        );
      }
    }
    final entries = _path.isEmpty ? null : snapshot.data!;
    final count = entries?.length ?? widget.library.directories.length;
    if (count == 0) return Center(child: Text('No subfolders'.tl));
    return ListView.builder(
      padding: context.modernTheme == null
          ? null
          : const EdgeInsets.only(bottom: 16),
      itemCount: count,
      itemBuilder: (context, index) {
        final entry = entries?[index];
        final path = entry?.path ?? widget.library.directories[index];
        return PanelListItem(
          index: index,
          count: count,
          child: ListTile(
            leading: Icon(
              Icons.folder_outlined,
              color: context.modernTheme == null
                  ? null
                  : context.colorScheme.primary,
            ),
            title: Text(
              entry?.name ?? path,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: const Icon(Icons.arrow_right),
            onTap: () => _open(path),
          ),
        );
      },
    );
  }
}
