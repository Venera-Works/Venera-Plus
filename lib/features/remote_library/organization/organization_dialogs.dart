part of 'organization_page.dart';

/// 对话框只收集编辑值。确认后由整理页面更新作品并重新生成方案。
class _WorkEditorDialog extends StatefulWidget {
  const _WorkEditorDialog({
    required this.work,
    required this.proposals,
    this.volume,
  });

  final OrganizationWork work;
  final List<OrganizationProposal> proposals;
  final OrganizationVolume? volume;

  @override
  State<_WorkEditorDialog> createState() => _WorkEditorDialogState();
}

class _WorkEditorDialogState extends State<_WorkEditorDialog> {
  late final _title = TextEditingController(text: widget.work.title);
  late String _author = widget.work.author;
  final _candidates = <String, bool>{};

  @override
  void initState() {
    super.initState();
    if (widget.volume == null) return;
    final work = widget.work;
    for (final plan in widget.proposals) {
      final other = plan.work;
      if (other == work || other.directory != work.directory) continue;
      // 同名目标不唯一时，分析器无法确定要操作的作品。
      _candidates[other.title] =
          !_candidates.containsKey(other.title) &&
          other.canRegroup &&
          !plan.duplicate &&
          plan.conflicts.isEmpty &&
          plan.moveConflicts.isEmpty &&
          validOrganizationTitle(other.title);
    }
  }

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final volume = widget.volume;
    final name = _title.text.trim();
    final valid = validOrganizationTitle(name);
    final unavailable = _candidates[name] == false;
    final matches = _candidates.entries
        .where(
          (item) =>
              item.value &&
              (name == widget.work.title ||
                  item.key.toLowerCase().contains(name.toLowerCase())),
        )
        .take(6)
        .toList();
    return ContentDialog(
      title: volume == null ? 'Edit comic details'.tl : 'Assign to work'.tl,
      content: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (volume != null) ...[
              Text(volume.file.name),
              Text(
                'Enter an existing or new title in this folder. Matching attachments will move with the file.'
                    .tl,
              ),
              const SizedBox(height: 12),
            ],
            TextFormField(
              controller: _title,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Title'.tl,
                errorText: !valid
                    ? 'Enter a valid file name.'.tl
                    : unavailable
                    ? 'This work cannot be used for regrouping. Enter another title.'
                          .tl
                    : null,
                errorMaxLines: 3,
                border: context.modernTheme == null
                    ? const OutlineInputBorder()
                    : null,
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (matches.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                'Choose an existing work in this folder'.tl,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Wrap(
                spacing: 8,
                children: [
                  for (final item in matches)
                    ActionChip(
                      label: Text(
                        item.key,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      tooltip: item.key,
                      onPressed: () => setState(() {
                        _title.value = TextEditingValue(
                          text: item.key,
                          selection: TextSelection.collapsed(
                            offset: item.key.length,
                          ),
                        );
                      }),
                    ),
                ],
              ),
            ],
            if (volume == null) ...[
              const SizedBox(height: 12),
              TextFormField(
                initialValue: _author,
                maxLength: 80,
                decoration: InputDecoration(
                  labelText: 'Author'.tl,
                  border: context.modernTheme == null
                      ? const OutlineInputBorder()
                      : null,
                ),
                onChanged: (text) => _author = text,
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => context.pop(), child: Text('Cancel'.tl)),
        FilledButton(
          onPressed:
              valid &&
                  !unavailable &&
                  (volume == null || name != widget.work.title)
              ? () => context.pop((title: name, author: _author.trim()))
              : null,
          child: Text('Save'.tl),
        ),
      ],
    );
  }
}

class _VolumeNumberDialog extends StatefulWidget {
  const _VolumeNumberDialog(this.volume);
  final OrganizationVolume volume;

  @override
  State<_VolumeNumberDialog> createState() => _VolumeNumberDialogState();
}

class _VolumeNumberDialogState extends State<_VolumeNumberDialog> {
  late String _value = widget.volume.serial;

  @override
  Widget build(BuildContext context) {
    final valid = RegExp(r'^\d{1,5}$').hasMatch(_value);
    return ContentDialog(
      title: 'Edit volume number'.tl,
      content: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.volume.file.name),
            const SizedBox(height: 12),
            TextFormField(
              autofocus: true,
              initialValue: widget.volume.serial,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'Volume number'.tl,
                helperText: 'Enter 1 to 5 digits.'.tl,
                border: context.modernTheme == null
                    ? const OutlineInputBorder()
                    : null,
              ),
              onChanged: (text) => setState(() => _value = text.trim()),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => context.pop(), child: Text('Cancel'.tl)),
        FilledButton(
          onPressed: valid && _value != widget.volume.serial
              ? () => context.pop(_value)
              : null,
          child: Text('Save'.tl),
        ),
      ],
    );
  }
}

class _OrganizationFilesDialog extends StatelessWidget {
  const _OrganizationFilesDialog({
    required this.files,
    required this.mode,
    this.plan,
  });

  final List<RemoteEntry> files;
  final OrganizationMode mode;
  final OrganizationProposal? plan;

  @override
  Widget build(BuildContext context) {
    final work = plan?.work;
    final volumes = {
      if (work != null)
        for (final volume in work.volumes) volume.file.path: volume,
    };
    final paths = {
      for (final change in plan?.moves ?? const <OrganizationChange>[])
        change.source!.path: change.destination,
    };
    return ContentDialog(
      title: '@count files'.tlParams({'count': files.length}),
      content: SizedBox(
        height: context.height * .62,
        width: 480,
        child: ListView.builder(
          itemCount: files.length,
          itemBuilder: (context, index) {
            final path = files[index].path;
            final volume = volumes[path];
            final destination = paths[path];
            return PanelListItem(
              index: index,
              count: files.length,
              child: ListTile(
                title: SelectableText(path),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (destination != null) SelectableText('→ $destination'),
                    if (volume != null)
                      Wrap(
                        children: [
                          if (mode == OrganizationMode.full && work!.canRegroup)
                            TextButton.icon(
                              onPressed: () =>
                                  context.pop((volume: volume, serial: false)),
                              icon: const Icon(Icons.drive_file_move_outline),
                              label: Text('Assign to work'.tl),
                            ),
                          if (mode != OrganizationMode.metadata &&
                              volume.canEditSerial)
                            TextButton.icon(
                              onPressed: () =>
                                  context.pop((volume: volume, serial: true)),
                              icon: const Icon(Icons.numbers),
                              label: Text(
                                [
                                  'Edit volume number'.tl,
                                  if (volume.serial.isNotEmpty) volume.serial,
                                ].join(' · '),
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
