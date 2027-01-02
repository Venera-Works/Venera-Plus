import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/bangumi/bangumi_api.dart';
import 'package:venera_plus/features/bangumi/bangumi_service.dart';
import 'package:venera_plus/features/bangumi/bangumi_server.dart';
import 'package:venera_plus/features/bangumi/bangumi_server_settings.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

Future<void> _saveBangumiSettings() => appdata.saveData();

enum BangumiSettingsField { server, token, autoSync, metadata }

class BangumiSettingsPage extends StatefulWidget {
  const BangumiSettingsPage({
    super.key,
    this.service,
    this.saveSettings = _saveBangumiSettings,
    this.launchTokenPage = _launchTokenPage,
    this.onConnectionChanged,
    this.probeServer = probeBangumiServer,
    this.pageBuilder,
    this.markField,
    this.onTokenEdited,
    this.onSavingChanged,
  });

  final BangumiService? service;
  final Future<void> Function() saveSettings;
  final Future<bool> Function(Uri uri) launchTokenPage;
  final VoidCallback? onConnectionChanged;
  final BangumiServerProbe probeServer;
  final Widget Function(Widget account, List<Widget> features, Widget server)?
  pageBuilder;
  final Widget Function(BangumiSettingsField field, Widget child)? markField;
  final ValueChanged<bool>? onTokenEdited;
  final ValueChanged<bool>? onSavingChanged;

  static Future<bool> _launchTokenPage(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  @override
  State<BangumiSettingsPage> createState() => _BangumiSettingsPageState();
}

class _BangumiSettingsPageState extends State<BangumiSettingsPage> {
  late final TextEditingController _tokenController;
  late bool _autoSyncEnabled;
  late bool _autoMetadataScrapeEnabled;
  bool _isConnecting = false;
  bool _isSavingAutoSync = false;
  bool _isSavingAutoMetadataScrape = false;
  int _pendingSaves = 0;
  bool _tokenVisible = false;
  late bool _savedConnectionInvalid;
  String? _tokenError;
  String? _errorMessage;

  BangumiService get _service => widget.service ?? BangumiService();

  // 验证连接和保存偏好可能同时进行，最后一个操作结束后才能离开。
  Future<T> _whileSaving<T>(Future<T> Function() save) async {
    _pendingSaves++;
    if (_pendingSaves == 1) widget.onSavingChanged?.call(true);
    try {
      return await save();
    } finally {
      _pendingSaves--;
      if (_pendingSaves == 0 && mounted) widget.onSavingChanged?.call(false);
    }
  }

  @override
  void initState() {
    super.initState();
    _tokenController = TextEditingController(
      text: _settingString('bangumiAccessToken'),
    );
    _autoSyncEnabled = _settingBool('bangumiAutoSyncEnabled', true);
    _autoMetadataScrapeEnabled = _settingBool(
      'bangumiAutoMetadataScrapeEnabled',
      false,
    );
    _savedConnectionInvalid = _service.isAuthenticationPaused;
  }

  @override
  void dispose() {
    _tokenController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget field(BangumiSettingsField id, Widget child) =>
        widget.markField?.call(id, child) ?? child;

    final username = _settingString('bangumiUsername');
    final errorStyle = TextStyle(color: Theme.of(context).colorScheme.error);
    final modern = context.modernTheme != null;
    final colors = context.colorScheme;
    final pageBuilder = widget.pageBuilder;
    final server = field(
      BangumiSettingsField.server,
      BangumiServerSetting(
        saveSettings: () => _whileSaving(widget.saveSettings),
        enabled: !_isConnecting,
        probe: widget.probeServer,
        onChanged: () {
          if (!mounted) return;
          setState(() {
            _savedConnectionInvalid = _service.isAuthenticationPaused;
            _tokenError = null;
            _errorMessage = null;
          });
        },
      ),
    );
    final credentials = <Widget>[
      if (pageBuilder == null) ...[server, const SizedBox(height: 12)],
      field(
        BangumiSettingsField.token,
        TextField(
          key: const Key('bangumi-token-field'),
          controller: _tokenController,
          enabled: !_isConnecting,
          obscureText: !_tokenVisible,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (text) {
            widget.onTokenEdited?.call(
              text.trim() != _settingString('bangumiAccessToken').trim(),
            );
            if (_tokenError != null) setState(() => _tokenError = null);
          },
          decoration: InputDecoration(
            labelText: 'Bangumi Access Token'.tl,
            errorText: _tokenError,
            errorMaxLines: 3,
            isDense: true,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(
                context.modernTheme?.controlRadius ?? 10,
              ),
            ),
            suffixIcon: IconButton(
              tooltip: (_tokenVisible ? 'Hide token' : 'Show token').tl,
              icon: Icon(
                _tokenVisible ? Icons.visibility_off : Icons.visibility,
              ),
              onPressed: () => setState(() => _tokenVisible = !_tokenVisible),
            ),
          ),
        ),
      ),
      const SizedBox(height: 12),
      OutlinedButton(
        style: modern ? null : actionButtonStyle,
        key: const Key('bangumi-apply-token'),
        onPressed: _applyForToken,
        child: Text('Apply for Access Token'.tl),
      ),
    ];
    final preferences = <Widget>[
      field(
        BangumiSettingsField.autoSync,
        SwitchListTile(
          key: const Key('bangumi-auto-sync'),
          contentPadding: modern || pageBuilder != null
              ? const EdgeInsets.symmetric(horizontal: 16)
              : EdgeInsets.zero,
          title: Text('Automatically sync after completing a chapter'.tl),
          value: _autoSyncEnabled,
          onChanged: _isSavingAutoSync ? null : _setAutoSyncEnabled,
        ),
      ),
      field(
        BangumiSettingsField.metadata,
        SettingSwitchTile(
          key: const Key('bangumi-auto-metadata-scrape'),
          contentPadding: modern || pageBuilder != null
              ? const EdgeInsets.symmetric(horizontal: 16)
              : EdgeInsets.zero,
          title: 'Automatic metadata scraping'.tl,
          help:
              'When enabled, Bangumi will be used to scrape comic metadata.'.tl,
          value: _autoMetadataScrapeEnabled,
          onChanged: _isSavingAutoMetadataScrape
              ? null
              : _setAutoMetadataScrapeEnabled,
        ),
      ),
    ];
    final connection = <Widget>[
      if (!modern && _savedConnectionInvalid) ...[
        const SizedBox(height: 4),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            'Bangumi connection is invalid. Please check your Access Token.'.tl,
            style: errorStyle,
          ),
        ),
      ],
      if (_errorMessage != null) ...[
        const SizedBox(height: 4),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(_errorMessage!, style: errorStyle),
        ),
      ],
      if (!modern && username.isNotEmpty && !_savedConnectionInvalid) ...[
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: Row(
            children: [
              Text('${'Connected as'.tl}: '),
              Expanded(child: Text(username, overflow: TextOverflow.ellipsis)),
            ],
          ),
        ),
      ],
      SizedBox(height: modern ? 8 : 16),
      FilledButton(
        style: modern ? null : actionButtonStyle,
        key: const Key('bangumi-connect'),
        onPressed: _isConnecting ? null : _connect,
        child: ButtonLoadingContent(
          isLoading: _isConnecting,
          child: Text(username.isEmpty ? 'Connect'.tl : 'Verify connection'.tl),
        ),
      ),
      if (username.isNotEmpty) ...[
        SizedBox(height: modern ? 8 : 12),
        OutlinedButton(
          style: modern ? null : actionButtonStyle,
          key: const Key('bangumi-disconnect'),
          onPressed: _isConnecting ? null : _disconnect,
          child: ButtonLoadingContent(
            isLoading: _isConnecting,
            child: Text('Disconnect'.tl),
          ),
        ),
      ],
    ];
    final status = <Widget>[
      if (modern) ...[
        Card(
          margin: EdgeInsets.zero,
          color: _savedConnectionInvalid
              ? colors.errorContainer
              : colors.primaryContainer,
          child: ListTile(
            leading: Icon(
              _savedConnectionInvalid
                  ? Icons.link_off_rounded
                  : username.isEmpty
                  ? Icons.person_outline
                  : Icons.person_rounded,
            ),
            textColor: _savedConnectionInvalid
                ? colors.onErrorContainer
                : colors.onPrimaryContainer,
            iconColor: _savedConnectionInvalid
                ? colors.onErrorContainer
                : colors.onPrimaryContainer,
            title: Text(
              _savedConnectionInvalid
                  ? 'Bangumi connection is invalid. Please check your Access Token.'
                        .tl
                  : username.isEmpty
                  ? 'Not connected'.tl
                  : 'Connected as'.tl,
            ),
            subtitle: username.isEmpty || _savedConnectionInvalid
                ? null
                : Text(username, overflow: TextOverflow.ellipsis),
          ),
        ),
        const SizedBox(height: 16),
      ],
    ];
    if (pageBuilder != null) {
      return pageBuilder(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [...status, ...credentials, ...connection],
        ),
        preferences,
        server,
      );
    }
    final body = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (modern) ...[
            ...status,
            Card(
              color: colors.surface,
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [...credentials, ...connection],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              color: colors.surface,
              clipBehavior: Clip.antiAlias,
              margin: EdgeInsets.zero,
              child: Column(children: preferences),
            ),
          ] else ...[
            ...credentials,
            const SizedBox(height: 12),
            ...preferences,
            ...connection,
          ],
        ],
      ),
    );
    return PopUpWidgetScaffold(title: 'Bangumi', body: body);
  }

  Future<void> _connect() async {
    if (_isConnecting) return;
    final token = _tokenController.text.trim();
    if (token.isEmpty) {
      setState(() => _tokenError = 'Access Token cannot be empty'.tl);
      return;
    }
    setState(() {
      _isConnecting = true;
      _tokenError = null;
      _errorMessage = null;
    });
    try {
      await _whileSaving(() => _service.connect(token));
      RemoteLibraryEngines.processAllCachedMetadata();
      widget.onConnectionChanged?.call();
      if (mounted) {
        widget.onTokenEdited?.call(false);
        setState(() => _savedConnectionInvalid = false);
        context.showMessage(message: 'Connection successful'.tl);
      }
    } catch (error) {
      if (!mounted) return;
      final isSavedToken = token == _settingString('bangumiAccessToken').trim();
      setState(() {
        if (error is BangumiApiException &&
            (error.statusCode == 401 || error.statusCode == 403)) {
          if (isSavedToken) {
            _savedConnectionInvalid = true;
          } else {
            _tokenError = 'Invalid Access Token'.tl;
          }
        } else {
          _tokenError = '${'Failed to connect to Bangumi'.tl}: $error';
        }
      });
      if (isSavedToken) {
        context.showMessage(message: 'Failed to connect to Bangumi'.tl);
      }
    } finally {
      if (mounted) setState(() => _isConnecting = false);
    }
  }

  Future<void> _applyForToken() async {
    try {
      final launched = await widget.launchTokenPage(
        Uri.parse(currentBangumiServer.tokenUrl),
      );
      if (!launched && mounted) {
        setState(() => _errorMessage = 'Failed to open Access Token page'.tl);
      } else if (launched && mounted) {
        setState(() => _errorMessage = null);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _errorMessage = 'Failed to open Access Token page'.tl);
      }
    }
  }

  void _preferenceSaveFailed(Object error, VoidCallback revert) {
    if (!mounted) return;
    final modern = context.modernTheme != null;
    final message = '${'Failed to save Bangumi settings'.tl}: $error';
    setState(() {
      revert();
      if (!modern) _errorMessage = message;
    });
    if (modern) context.showMessage(message: message);
  }

  Future<void> _setAutoSyncEnabled(bool value) async {
    if (_isSavingAutoSync) return;
    final previous = _autoSyncEnabled;
    setState(() {
      _autoSyncEnabled = value;
      _isSavingAutoSync = true;
    });
    appdata.settings['bangumiAutoSyncEnabled'] = value;
    try {
      await _whileSaving(widget.saveSettings);
      if (mounted && context.modernTheme == null) {
        setState(() => _errorMessage = null);
      }
    } catch (error) {
      appdata.settings['bangumiAutoSyncEnabled'] = previous;
      _preferenceSaveFailed(error, () => _autoSyncEnabled = previous);
    } finally {
      if (mounted) setState(() => _isSavingAutoSync = false);
    }
  }

  Future<void> _setAutoMetadataScrapeEnabled(bool value) async {
    if (_isSavingAutoMetadataScrape) return;
    final previous = _autoMetadataScrapeEnabled;
    setState(() {
      _autoMetadataScrapeEnabled = value;
      _isSavingAutoMetadataScrape = true;
    });
    appdata.settings['bangumiAutoMetadataScrapeEnabled'] = value;
    try {
      await _whileSaving(widget.saveSettings);
      if (value && _service.isConnected) {
        RemoteLibraryEngines.processAllCachedMetadata();
      }
      if (mounted && context.modernTheme == null) {
        setState(() => _errorMessage = null);
      }
    } catch (error) {
      appdata.settings['bangumiAutoMetadataScrapeEnabled'] = previous;
      _preferenceSaveFailed(error, () => _autoMetadataScrapeEnabled = previous);
    } finally {
      if (mounted) setState(() => _isSavingAutoMetadataScrape = false);
    }
  }

  String _settingString(String key) {
    final value = appdata.settings[key];
    return value is String ? value : '';
  }

  bool _settingBool(String key, bool fallback) {
    final value = appdata.settings[key];
    return value is bool ? value : fallback;
  }

  Future<void> _disconnect() async {
    if (_isConnecting) return;
    setState(() => _isConnecting = true);
    try {
      await _whileSaving(_service.disconnect);
      widget.onConnectionChanged?.call();
      if (!mounted) return;
      _tokenController.clear();
      widget.onTokenEdited?.call(false);
      setState(() {
        _savedConnectionInvalid = false;
        _tokenError = null;
        _errorMessage = null;
        _tokenVisible = false;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _errorMessage = '${'Failed to disconnect from Bangumi'.tl}: $error';
        });
      }
    } finally {
      if (mounted) setState(() => _isConnecting = false);
    }
  }
}
