import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'ai_service.dart';

Future<bool?> showAiServiceEditor(
  BuildContext context, {
  AiProfile? profile,
}) async {
  var selected = false;
  if (profile != null) {
    try {
      selected = (await AiService.instance.activeProfile())?.id == profile.id;
    } on AiServiceException catch (error) {
      if (context.mounted) context.showMessage(message: error.message);
      return null;
    }
  }
  if (!context.mounted) return null;
  return showPopUpWidget<bool?>(
    context,
    _AiEditor(profile: profile, selected: selected),
  );
}

class _AiEditor extends StatefulWidget {
  const _AiEditor({required this.profile, required this.selected});

  final AiProfile? profile;
  final bool selected;

  @override
  State<_AiEditor> createState() => _AiEditorState();
}

class _AiEditorState extends State<_AiEditor> {
  late final _name = TextEditingController(text: widget.profile?.name);
  late final _url = TextEditingController(text: widget.profile?.address);
  final _key = TextEditingController();
  late final _model = TextEditingController(text: widget.profile?.model);
  late bool _selected = widget.selected;
  bool _removeKey = false;
  bool _saving = false;
  bool _listing = false;
  CancelToken? _request;
  String? _error;
  String? _success;
  Uri? _keyAddress;

  bool get _busy => _request != null || _saving;

  Uri? get _address {
    try {
      return AiProfile.parseBaseUrl(_url.text, previous: widget.profile);
    } on AiServiceException {
      return null;
    }
  }

  bool get _canReuseKey =>
      widget.profile?.hasKey == true &&
      _address == widget.profile!.baseUrl &&
      _key.text.isEmpty;

  bool get _keepKey => !_removeKey && _canReuseKey;

  @override
  void dispose() {
    _request?.cancel();
    _name.dispose();
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  void _edited(String _) {
    setState(() {
      _success = null;
      _error = null;
    });
  }

  void _addressChanged(String text) {
    // 新输入的密钥也与当前接口绑定，切换服务地址时须重新填写。
    if (_key.text.isNotEmpty && _keyAddress != _address) {
      _key.clear();
      _keyAddress = null;
    }
    _edited(text);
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
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _error = null;
    });
    // 编辑器在弹窗自带的 Navigator 内，保存期间用户可能已经关闭外层弹窗。
    final route = ModalRoute.of(Navigator.of(context).context);
    try {
      await AiService.instance.save(_draft(), selectForOrganization: _selected);
      if (mounted && route?.isCurrent == true) {
        Navigator.of(context, rootNavigator: true).pop(true);
      }
    } on AiServiceException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _probe({required bool listModels}) async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    final token = CancelToken();
    final route = ModalRoute.of(Navigator.of(context).context);
    setState(() {
      _error = null;
      _success = null;
      _listing = listModels;
      _request = token;
    });
    try {
      final profile = _draft();
      if (listModels) {
        final models = await AiService.instance.models(profile, token);
        if (!mounted || token.isCancelled || route?.isCurrent != true) return;
        final selected = await showPopUpWidget<String?>(
          context,
          _ModelPicker(models, profile.model),
        );
        if (mounted && selected != null) _model.text = selected;
      } else {
        final watch = Stopwatch()..start();
        await AiService.instance.complete(
          profile: profile,
          system: 'Reply with OK.',
          prompt: 'Ping',
          cancelToken: token,
          isTest: true,
        );
        watch.stop();
        if (mounted && !token.isCancelled) {
          _success = 'Connection successful · @ms ms'.tlParams({
            'ms': watch.elapsedMilliseconds,
          });
        }
      }
    } on AiServiceException catch (error) {
      if (mounted && !token.isCancelled) _error = error.message;
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final savedKey = widget.profile?.hasKey == true;
    final address = _address;
    final theme = Theme.of(context);
    final modern = context.modernTheme;
    return PopUpWidgetScaffold(
      title: widget.profile == null
          ? 'Add AI service'.tl
          : 'Edit AI service'.tl,
      body: ListView(
        padding: const EdgeInsets.all(16),
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        children: [
          TextField(
            controller: _name,
            enabled: !_busy,
            textInputAction: TextInputAction.next,
            onChanged: _edited,
            decoration: InputDecoration(labelText: 'Service name'.tl),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _url,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: _addressChanged,
            decoration: InputDecoration(
              labelText: 'Base URL'.tl,
              hintText: 'https://api.openai.com/v1',
              helperText: address?.scheme == 'http'
                  ? 'HTTP sends requests in plain text.'.tl
                  : 'Enter a base URL or a full chat/completions or models URL.'
                        .tl,
              helperMaxLines: 3,
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _key,
            enabled: !_busy && address != null,
            obscureText: true,
            autocorrect: false,
            textInputAction: TextInputAction.next,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            onChanged: (text) {
              _keyAddress = _address;
              _edited(text);
            },
            decoration: InputDecoration(
              labelText: 'API key (optional)'.tl,
              helperMaxLines: 3,
              helperText: _keepKey
                  ? 'Leave blank to keep the saved key.'.tl
                  : savedKey && _key.text.isEmpty
                  ? 'Saving will remove the previous key.'.tl
                  : null,
              suffixIcon: _canReuseKey
                  ? IconButton(
                      tooltip: _removeKey ? 'Undo'.tl : 'Remove saved key'.tl,
                      onPressed: _busy
                          ? null
                          : () {
                              _removeKey = !_removeKey;
                              _edited('');
                            },
                      icon: Icon(_removeKey ? Icons.undo : Icons.clear),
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
            onChanged: _edited,
            decoration: InputDecoration(
              labelText: 'Model'.tl,
              hintText: 'Enter or select a model.'.tl,
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('Use by default for cloud file organization'.tl),
            subtitle: Text(
              _selected
                  ? 'AI identification will be on by default. You decide which names to send.'
                        .tl
                  : widget.selected
                  ? 'Saving will switch the default back to local rules.'.tl
                  : 'Save without changing the default. You can select this service for a single scan.'
                        .tl,
            ),
            value: _selected,
            onChanged: _busy
                ? null
                : (value) => setState(() => _selected = value),
          ),
          const SizedBox(height: 8),
          Text(
            'Keys are stored in plain text on this device and excluded from .venera backups and sync. Testing sends a short message and may incur charges.'
                .tl,
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          if (_error != null || _success != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _error ?? _success!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: _error == null
                      ? context.colorScheme.primary
                      : context.colorScheme.error,
                ),
              ),
            ),
          if (_request != null) ...[
            Text(_listing ? 'Loading models…'.tl : 'Testing connection…'.tl),
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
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
                  style: modern == null ? actionButtonStyle : null,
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

class _ModelPicker extends StatefulWidget {
  const _ModelPicker(this.models, this.selected);

  final List<String> models;
  final String selected;

  @override
  State<_ModelPicker> createState() => _ModelPickerState();
}

class _ModelPickerState extends State<_ModelPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final models = _query.isEmpty
        ? widget.models
        : widget.models
              .where((id) => id.toLowerCase().contains(_query))
              .toList();
    return PopUpWidgetScaffold(
      title: 'Model'.tl,
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search),
                labelText: 'Search models'.tl,
              ),
              onChanged: (value) =>
                  setState(() => _query = value.trim().toLowerCase()),
            ),
          ),
          Expanded(
            child: models.isEmpty
                ? Center(child: Text('No matching models'.tl))
                : ListView.builder(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    itemCount: models.length,
                    itemBuilder: (context, index) {
                      final model = models[index];
                      final selected = model == widget.selected;
                      return ListTile(
                        selected: selected,
                        title: Text(model),
                        trailing: selected ? const Icon(Icons.check) : null,
                        onTap: () => Navigator.of(
                          context,
                          rootNavigator: true,
                        ).pop(model),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
