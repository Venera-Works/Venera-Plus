import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'ai_service.dart';

class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({super.key});

  @override
  State<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends State<AiSettingsPage> {
  final _service = AiService.instance;
  AiConfiguration? _settings;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh([Future<void> Function()? change]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await change?.call();
      final settings = await _service.settings();
      if (!mounted) return;
      setState(() {
        _settings = settings;
        _error = null;
      });
    } on AiServiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit([AiProfile? profile]) async {
    await showPopUpWidget<void>(context, _AiEditor(profile: profile));
    if (mounted) await _refresh();
  }

  void _delete(AiProfile profile) {
    showConfirmDialog(
      context: context,
      title: 'Delete AI service?'.tl,
      content: 'Delete @name and its saved API key from this device?'.tlParams({
        'name': profile.name,
      }),
      confirmText: 'Delete',
      btnColor: context.colorScheme.error,
      onConfirm: () => _refresh(() => _service.delete(profile.id)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final profiles = settings?.profiles ?? const <AiProfile>[];
    final selected = profiles.indexWhere((p) => p.id == settings?.activeId);
    final modern = context.modernTheme;
    final title = Text('Cloud file organization'.tl);
    final selector = Select(
      current: selected < 0 ? 'Off'.tl : profiles[selected].name,
      values: profiles.isEmpty || _busy
          ? const []
          : ['Off'.tl, for (final p in profiles) p.name],
      selectedIndex: selected + 1,
      minWidth: 64,
      onTap: _busy
          ? null
          : (index) => _refresh(
              () => _service.select(index == 0 ? null : profiles[index - 1].id),
            ),
    );
    final controls = [
      if (_busy) const LinearProgressIndicator(),
      if (_error != null)
        ListTile(
          title: Text(
            _error!,
            style: TextStyle(color: context.colorScheme.error),
          ),
          trailing: TextButton(
            onPressed: _busy ? null : () => _refresh(),
            child: Text('Retry'.tl),
          ),
        ),
      ListTile(
        title: modern == null
            ? title
            : OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                overflowAlignment: OverflowBarAlignment.end,
                spacing: 12,
                children: [title, selector],
              ),
        trailing: modern == null ? selector : null,
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: Text(
          'Add an OpenAI-compatible service and select it above. Requests are sent only when you list models, test a connection or start AI organization.'
              .tl,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: modern == null ? null : context.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    ];
    final rows = [
      for (final profile in profiles)
        ListTile(
          title: Text(
            profile.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${profile.baseUrl.host} · ${profile.model}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: _busy ? null : () => _edit(profile),
          trailing: IconButton(
            tooltip: 'Delete'.tl,
            icon: const Icon(Icons.delete_outline),
            onPressed: _busy ? null : () => _delete(profile),
          ),
        ),
    ];
    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(
          title: Text('AI services'.tl),
          actions: [
            TextButton.icon(
              style: modern == null ? actionButtonStyle : null,
              icon: const Icon(Icons.add),
              label: Text('Add'.tl),
              onPressed: _busy || settings == null ? null : () => _edit(),
            ),
          ],
        ),
        if (modern == null)
          SliverList.list(children: [...controls, ...rows])
        else ...[
          SliverToBoxAdapter(
            child: Card(
              margin: const EdgeInsets.all(16),
              clipBehavior: Clip.antiAlias,
              semanticContainer: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: controls,
              ),
            ),
          ),
          if (rows.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
              sliver: DecoratedSliver(
                decoration: BoxDecoration(
                  color: context.colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(modern.panelRadius),
                ),
                sliver: SliverList.separated(
                  itemCount: rows.length,
                  itemBuilder: (context, index) => Material(
                    type: MaterialType.transparency,
                    child: rows[index],
                  ),
                  separatorBuilder: (context, index) => Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: context.colorScheme.outlineVariant,
                  ),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _AiEditor extends StatefulWidget {
  const _AiEditor({required this.profile});

  final AiProfile? profile;

  @override
  State<_AiEditor> createState() => _AiEditorState();
}

class _AiEditorState extends State<_AiEditor> {
  late final _name = TextEditingController(text: widget.profile?.name);
  late final _url = TextEditingController(
    text: widget.profile?.baseUrl.toString(),
  );
  final _key = TextEditingController();
  late final _model = TextEditingController(text: widget.profile?.model);
  bool _removeKey = false;
  bool _saving = false;
  CancelToken? _request;
  String? _error;
  bool get _busy => _request != null || _saving;

  bool get _keepKey =>
      !_removeKey &&
      widget.profile?.hasKey == true &&
      _url.text.trim() == widget.profile!.baseUrl.toString() &&
      _key.text.isEmpty;

  @override
  void dispose() {
    _request?.cancel();
    _name.dispose();
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  AiProfile _draft() => AiProfile(
    previous: widget.profile,
    name: _name.text,
    address: _url.text,
    apiKey: _keepKey ? null : _key.text,
    model: _model.text,
  );

  Future<void> _save() async {
    if (_busy) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    // 编辑器在弹窗自带的 Navigator 内，保存期间用户可能已经关闭外层弹窗。
    final route = ModalRoute.of(Navigator.of(context).context);
    try {
      await AiService.instance.save(_draft());
      if (mounted && route?.isCurrent == true) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    } on AiServiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _probe({required bool listModels}) async {
    if (_busy) return;
    final token = CancelToken();
    final route = ModalRoute.of(Navigator.of(context).context);
    setState(() {
      _error = null;
      _request = token;
    });
    try {
      final profile = _draft();
      if (listModels) {
        final models = await AiService.instance.models(profile, token);
        if (!mounted || token.isCancelled || route?.isCurrent != true) return;
        final index = models.indexOf(profile.model);
        final selected = await showSelectDialog(
          title: 'Model'.tl,
          options: models,
          initialIndex: index < 0 ? null : index,
        );
        if (mounted && selected != null) _model.text = models[selected];
      } else {
        await AiService.instance.complete(
          profile: profile,
          system: 'Reply with OK.',
          prompt: 'Ping',
          cancelToken: token,
        );
        if (mounted && !token.isCancelled && route?.isCurrent == true) {
          context.showMessage(message: 'Connection successful'.tl);
        }
      }
    } on AiServiceException catch (error) {
      if (mounted && !token.isCancelled) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final savedKey = widget.profile?.hasKey == true;
    return PopUpWidgetScaffold(
      title: widget.profile == null
          ? 'Add AI service'.tl
          : 'Edit AI service'.tl,
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _name,
            enabled: !_busy,
            decoration: InputDecoration(labelText: 'Service name'.tl),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _url,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Base URL'.tl,
              hintText: 'https://api.openai.com/v1',
              helperText: Uri.tryParse(_url.text.trim())?.scheme == 'http'
                  ? 'HTTP sends requests in plain text.'.tl
                  : 'A bare host uses /v1. Include any custom API path.'.tl,
              helperMaxLines: 3,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _key,
            enabled: !_busy,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'API key (optional)'.tl,
              helperMaxLines: 3,
              helperText: _keepKey
                  ? 'Leave blank to keep the saved key.'.tl
                  : savedKey && _key.text.isEmpty
                  ? 'Saving will remove the previous key.'.tl
                  : null,
              suffixIcon: _keepKey
                  ? IconButton(
                      tooltip: 'Remove saved key'.tl,
                      onPressed: _busy
                          ? null
                          : () => setState(() => _removeKey = true),
                      icon: const Icon(Icons.clear),
                    )
                  : null,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _model,
            enabled: !_busy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(labelText: 'Model'.tl),
          ),
          const SizedBox(height: 12),
          Text(
            'Keys are stored in plain text on this device and excluded from .venera backups and sync. Testing sends a short message and may incur charges.'
                .tl,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          if (_error != null)
            Text(_error!, style: TextStyle(color: context.colorScheme.error)),
          if (_request != null) const LinearProgressIndicator(),
          Wrap(
            spacing: 8,
            alignment: WrapAlignment.end,
            children: [
              if (_request != null)
                TextButton(
                  onPressed: () => _request?.cancel(),
                  child: Text('Cancel'.tl),
                )
              else ...[
                TextButton(
                  onPressed: _busy ? null : () => _probe(listModels: true),
                  child: Text('List models'.tl),
                ),
                TextButton(
                  onPressed: _busy ? null : () => _probe(listModels: false),
                  child: Text('Test connection'.tl),
                ),
                FilledButton(
                  style: context.modernTheme == null ? actionButtonStyle : null,
                  onPressed: _busy ? null : _save,
                  child: ButtonLoadingContent(
                    isLoading: _saving,
                    child: Text('Save'.tl),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
