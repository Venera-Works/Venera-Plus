part of 'organization_page.dart';

/// 对话框只收集编辑值。确认后由整理页面更新作品并重新生成方案。
class _WorkEditorDialog extends StatefulWidget {
  const _WorkEditorDialog({
    required this.work,
    required this.proposals,
    required this.canEditAuthor,
    this.volume,
  });

  final OrganizationWork work;
  final List<OrganizationProposal> proposals;
  final bool canEditAuthor;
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
    final editAuthor = volume == null && widget.canEditAuthor;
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
            if (editAuthor) ...[
              const SizedBox(height: 12),
              TextFormField(
                initialValue: _author,
                maxLength: 80,
                decoration: InputDecoration(
                  labelText: 'Author'.tl,
                  helperText:
                      'The author is saved only in newly created metadata.'.tl,
                  helperMaxLines: 3,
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
              ? () => context.pop((
                  title: name,
                  author: editAuthor ? _author.trim() : widget.work.author,
                ))
              : null,
          child: Text('Save'.tl),
        ),
      ],
    );
  }
}

class _VolumeNumberDialog extends StatefulWidget {
  const _VolumeNumberDialog(this.volume, {required this.smartLayout});
  final OrganizationVolume volume;
  final bool smartLayout;

  @override
  State<_VolumeNumberDialog> createState() => _VolumeNumberDialogState();
}

class _VolumeNumberDialogState extends State<_VolumeNumberDialog> {
  late String _value = widget.volume.serial;
  late final bool _editUnit =
      widget.smartLayout && OrganizationAnalyzer.canEditUnit(widget.volume);
  late final String _initialUnit = widget.volume.number.unit.isEmpty
      ? '卷'
      : widget.volume.number.unit;
  late String _unit = _initialUnit;

  @override
  Widget build(BuildContext context) {
    final valid = RegExp(r'^\d{1,5}$').hasMatch(_value);
    final units = {'卷': 'Volume'.tl, '话': 'Episode'.tl, '章': 'Chapter'.tl};
    final changed = _value != widget.volume.serial || _unit != _initialUnit;
    return ContentDialog(
      title: widget.smartLayout ? 'Edit number'.tl : 'Edit volume number'.tl,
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
                labelText: widget.smartLayout
                    ? 'Number'.tl
                    : 'Volume number'.tl,
                suffixText: widget.smartLayout && !_editUnit
                    ? units[_unit]
                    : null,
                helperText: 'Enter 1 to 5 digits.'.tl,
                border: context.modernTheme == null
                    ? const OutlineInputBorder()
                    : null,
              ),
              onChanged: (text) => setState(() => _value = text.trim()),
            ),
            if (_editUnit) ...[
              const SizedBox(height: 12),
              Select(
                title: Text('Numbering unit'.tl),
                current: units[_unit],
                values: units.values.toList(),
                onTap: (index) =>
                    setState(() => _unit = units.keys.elementAt(index)),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => context.pop(), child: Text('Cancel'.tl)),
        FilledButton(
          onPressed: valid && changed
              ? () => context.pop((
                  serial: _value,
                  unit: _editUnit ? _unit : null,
                ))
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
    required this.groupByTitle,
    required this.renameFiles,
    this.plan,
  });

  final List<RemoteEntry> files;
  final bool groupByTitle;
  final bool renameFiles;
  final OrganizationProposal? plan;

  @override
  Widget build(BuildContext context) {
    final work = plan?.work;
    final smartLayout = work?.smartLayout ?? false;
    final volumes = {
      if (work != null)
        for (final volume in work.volumes) volume.file.path: volume,
    };
    final paths = {
      for (final change in plan?.moves ?? const <OrganizationChange>[])
        change.source!.path: change.destination,
      for (final change in plan?.selectedMoves ?? const <OrganizationChange>[])
        if (change.isMetadataBackup) change.source!.path: change.destination,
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
                          if (groupByTitle && work!.canRegroup)
                            TextButton.icon(
                              onPressed: () =>
                                  context.pop((volume: volume, serial: false)),
                              icon: const Icon(Icons.drive_file_move_outline),
                              label: Text('Assign to work'.tl),
                            ),
                          if (renameFiles && volume.canEditSerial)
                            TextButton.icon(
                              onPressed: () =>
                                  context.pop((volume: volume, serial: true)),
                              icon: const Icon(Icons.numbers),
                              label: Text(
                                [
                                  smartLayout
                                      ? 'Edit number'.tl
                                      : 'Edit volume number'.tl,
                                  if (volume.serial.isNotEmpty)
                                    if (smartLayout)
                                      switch (volume.number.unit) {
                                        '话' => 'Episode @ep'.tlParams({
                                          'ep': volume.serial,
                                        }),
                                        '章' => 'Chapter @ep'.tlParams({
                                          'ep': volume.serial,
                                        }),
                                        _ => 'Volume @ep'.tlParams({
                                          'ep': volume.serial,
                                        }),
                                      }
                                    else
                                      volume.serial,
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

/// 仅对照识别时的原始信息，编辑或归组后的方案由作品行单独展示。
class _RecognitionDetails extends StatelessWidget {
  const _RecognitionDetails({required this.work});

  final OrganizationWork work;

  Widget _comparison(BuildContext context, OrganizationRecognition record) {
    final ai = record.ai;
    String labelFor(String serial, String unit) => switch (unit) {
      '卷' => 'Volume @ep'.tlParams({'ep': serial}),
      '话' => 'Episode @ep'.tlParams({'ep': serial}),
      '章' => 'Chapter @ep'.tlParams({'ep': serial}),
      _ => record.unit.isNotEmpty ? serial : '${'Volume number'.tl} $serial',
    };
    // 合卷、合话沿用本地范围，模型只补充单位。
    final serial = ai.serial.isEmpty && record.unit.isNotEmpty
        ? record.localSerial
        : ai.serial;
    final local = [
      record.localTitle,
      if (record.localSerial.isNotEmpty)
        labelFor(record.localSerial, record.localUnit),
    ].join(' · ');
    final suggestion = [
      if (ai.title.isEmpty)
        'No title identified'.tl
      else if (ai.title == record.localTitle)
        'Same title as local result'.tl
      else
        ai.title,
      if (serial.isNotEmpty) labelFor(serial, record.unit),
      if (record.edition.isNotEmpty) record.edition,
      if (ai.author.isNotEmpty) '${'Author'.tl} ${ai.author}',
      if (ai.review) 'Needs review'.tl,
    ].join(' · ');
    final label = Theme.of(context).textTheme.labelMedium?.copyWith(
      color: context.colorScheme.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: SelectableText.rich(
        TextSpan(
          children: [
            if (record.fileName.isNotEmpty) ...[
              TextSpan(text: '${'Original file'.tl} · ', style: label),
              TextSpan(text: '${record.fileName}\n'),
            ],
            TextSpan(text: '${'Local result'.tl} · ', style: label),
            TextSpan(text: '$local\n'),
            TextSpan(text: '${'AI suggestion'.tl} · ', style: label),
            TextSpan(
              text: suggestion,
              style: record.changed
                  ? TextStyle(color: context.colorScheme.primary)
                  : null,
            ),
          ],
        ),
        key: PageStorageKey(record.id),
        style: Theme.of(context).textTheme.bodyMedium,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final records = work.recognitions.toList(growable: false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final record in records.take(2)) _comparison(context, record),
        if (records.length > 2)
          TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (context) => ContentDialog(
                title: 'Recognition details'.tl,
                content: SizedBox(
                  height: context.height * .62,
                  width: 480,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: records.length,
                    itemBuilder: (context, index) =>
                        _comparison(context, records[index]),
                    separatorBuilder: (context, index) =>
                        const Divider(height: 1),
                  ),
                ),
              ),
            ),
            child: Text(
              'View all @count comparisons'.tlParams({'count': records.length}),
            ),
          ),
      ],
    );
  }
}

/// 查询授权只包含勾选的作品。跳过返回空集合，关闭对话框则取消本次操作。
class _BangumiLookupDialog extends StatefulWidget {
  const _BangumiLookupDialog({required this.works});

  final List<OrganizationWork> works;

  @override
  State<_BangumiLookupDialog> createState() => _BangumiLookupDialogState();
}

class _BangumiLookupDialogState extends State<_BangumiLookupDialog> {
  late final _selected = {for (final work in widget.works) work.id};

  @override
  Widget build(BuildContext context) {
    final works = widget.works;
    final allSelected = _selected.length == works.length;
    return ContentDialog(
      title: 'Review Bangumi lookup'.tl,
      content: SizedBox(
        width: 480,
        height: context.height * .5,
        child: ListView.builder(
          primary: false,
          itemCount: works.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Bangumi will match the selected titles and available author names. Images and cloud account details stay private.'
                          .tl,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'This only authorizes a lookup. No placeholder metadata is created for unmatched works.'
                          .tl,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    if (works.length > 1)
                      TextButton(
                        onPressed: () => setState(() {
                          if (allSelected) {
                            _selected.clear();
                          } else {
                            _selected.addAll(works.map((work) => work.id));
                          }
                        }),
                        child: Text(
                          allSelected ? 'Deselect all'.tl : 'Select all'.tl,
                        ),
                      ),
                  ],
                ),
              );
            }
            final work = works[index - 1];
            return PanelListItem(
              index: index - 1,
              count: works.length,
              child: CheckboxListTile(
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(work.title),
                subtitle: work.author.isEmpty ? null : Text(work.author),
                value: _selected.contains(work.id),
                onChanged: (checked) => setState(() {
                  if (checked!) {
                    _selected.add(work.id);
                  } else {
                    _selected.remove(work.id);
                  }
                }),
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(onPressed: () => context.pop(), child: Text('Cancel'.tl)),
        TextButton(
          onPressed: () => context.pop(<String>{}),
          child: Text('Skip lookup'.tl),
        ),
        FilledButton(
          onPressed: _selected.isEmpty ? null : () => context.pop(_selected),
          child: Text(
            'Look up @count works'.tlParams({'count': _selected.length}),
          ),
        ),
      ],
    );
  }
}
