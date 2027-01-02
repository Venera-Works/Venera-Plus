import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart'
    show OrganizationHistoryPage, chooseOrganizationTarget;
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/settings.dart';

import 'ai_service.dart';
import 'ai_service_editor.dart';

class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({super.key, this.manageOnly = false});

  /// 整理流程内只管理服务，避免从设置再次进入同一流程。
  final bool manageOnly;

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
    await showAiServiceEditor(context, profile: profile);
    // 即使未保存，已配置服务的连接测试也可能产生新的用量。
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

  Future<void> _organize() async {
    await chooseOrganizationTarget(context);
    if (mounted) await _refresh();
  }

  Future<void> _history() async {
    await Navigator.of(
      context,
      rootNavigator: true,
    ).context.to<bool>(() => const OrganizationHistoryPage());
  }

  Widget _organizer(AiConfiguration? settings) {
    final active = settings?.active;
    final theme = Theme.of(context).textTheme;
    final colors = context.colorScheme;
    final classic = context.modernTheme == null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                active == null
                    ? Icons.rule_folder_outlined
                    : Icons.auto_awesome_outlined,
                size: 18,
                color: colors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  active == null
                      ? 'Local rules · No AI requests'.tl
                      : 'Default: @name · @model'.tlParams({
                          'name': active.name,
                          'model': active.model,
                        }),
                  style: theme.labelLarge?.copyWith(color: colors.primary),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Choose a folder and tap Organize to preview file changes and metadata. Confirm once to write to the drive.'
                .tl,
            style: theme.bodyMedium,
          ),
          if (settings?.profiles.isNotEmpty == true) ...[
            const SizedBox(height: 4),
            Text(
              active == null
                  ? 'Select a default service below or choose one in Advanced for this scan.'
                        .tl
                  : 'Organize sends file and nearby folder names to AI. Charges may apply. Use Advanced to change what you send.'
                        .tl,
              style: theme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                key: const ValueKey('start-cloud-organization'),
                style: classic ? actionButtonStyle : null,
                onPressed: _busy ? null : _organize,
                icon: const Icon(Icons.drive_file_move_outline),
                label: Text('Start organizing'.tl),
              ),
              TextButton.icon(
                style: classic ? actionButtonStyle : null,
                onPressed: _history,
                icon: const Icon(Icons.history),
                label: Text(SettingEntry.aiOrganizationHistory.title),
              ).markSetting(context, SettingEntry.aiOrganizationHistory),
            ],
          ),
        ],
      ),
    ).markSetting(context, SettingEntry.aiOrganization);
  }

  Widget _services(AiConfiguration settings) {
    final colors = context.colorScheme;
    final activeId = settings.active?.id;
    return RadioGroup<String>(
      groupValue: activeId ?? '',
      onChanged: (id) {
        if (_busy || id == null || id == (activeId ?? '')) return;
        _refresh(() => _service.select(id.isEmpty ? null : id));
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text(
              'Default for cloud file organization'.tl,
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          RadioListTile<String>(
            value: '',
            enabled: !_busy,
            title: Text('Local rules'.tl),
            subtitle: Text(
              'Do not send names to AI unless you choose a service for a scan.'
                  .tl,
            ),
          ),
          for (final profile in settings.profiles)
            RadioListTile<String>(
              key: ValueKey(profile.id),
              value: profile.id,
              enabled: !_busy,
              selected: profile.id == activeId,
              title: Text(
                profile.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                '${profile.model}\n${profile.baseUrl.authority}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              isThreeLine: true,
              secondary: PopupMenuButton<String>(
                tooltip: 'Manage @name'.tlParams({'name': profile.name}),
                enabled: !_busy,
                onSelected: (action) {
                  if (action == 'edit') {
                    _edit(profile);
                  } else {
                    _delete(profile);
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'edit',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.edit_outlined),
                      title: Text('Edit and test'.tl),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'delete',
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_outline, color: colors.error),
                      title: Text(
                        'Delete'.tl,
                        style: TextStyle(color: colors.error),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _usage(AiConfiguration settings) {
    final usage = {
      for (final profile in settings.profiles)
        profile: settings.usageFor(profile.id),
    };
    final requests = usage.values.fold(0, (sum, value) => sum + value.requests);
    final tokens = usage.values.fold(
      0,
      (sum, value) => sum + value.totalTokens,
    );
    final missing = usage.values.fold(
      0,
      (sum, value) => sum + value.unreportedRequests,
    );
    return ExpansionTile(
      key: const PageStorageKey('ai-usage'),
      leading: const Icon(Icons.query_stats_outlined),
      title: Text(SettingEntry.aiUsage.title),
      subtitle: Text(
        requests == 0
            ? 'No recorded requests yet'.tl
            : '@count requests · @tokens reported tokens'.tlParams({
                'count': requests,
                'tokens': tokens,
              }),
      ),
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      children: [
        for (final entry in usage.entries)
          if (entry.value.requests > 0)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(entry.key.name),
              subtitle: Text(
                'Organization @organize · Tests @tests · @tokens tokens'
                    .tlParams({
                      'organize': entry.value.organizationRequests,
                      'tests': entry.value.testRequests,
                      'tokens': entry.value.totalTokens,
                    }),
              ),
            ),
        if (missing > 0)
          Text(
            'No token count was reported for @count requests.'.tlParams({
              'count': missing,
            }),
          ),
        Text(
          'Counts successful chats with saved settings on this device. Draft tests and model lists are excluded. Check billing with your provider.'
              .tl,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (requests > 0)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => showConfirmDialog(
                      context: context,
                      title: 'Reset AI usage?'.tl,
                      content:
                          'This only clears counts on this device. Your services and provider billing stay unchanged.'
                              .tl,
                      confirmText: 'Reset',
                      onConfirm: () => _refresh(() => _service.clearUsage()),
                    ),
              child: Text('Reset usage'.tl),
            ),
          ),
      ],
    ).markSetting(context, SettingEntry.aiUsage);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    if (_busy && settings == null) {
      return SmoothCustomScrollView(
        slivers: [
          SliverAppbar(title: Text('AI services'.tl)),
          const SliverToBoxAdapter(child: LinearProgressIndicator()),
        ],
      );
    }
    final hasProfiles = settings?.profiles.isNotEmpty == true;
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(
          title: Text('AI services'.tl),
          actions: [
            IconButton(
              tooltip: 'Add AI service'.tl,
              icon: const Icon(Icons.add),
              onPressed: _busy || settings == null ? null : () => _edit(),
            ),
          ],
        ),
        if (_error case final error?)
          ListTile(
            title: Text(
              error,
              style: TextStyle(color: context.colorScheme.error),
            ),
            trailing: TextButton(
              onPressed: _busy ? null : () => _refresh(),
              child: Text('Retry'.tl),
            ),
          ),
        if (!widget.manageOnly) ...[
          SettingPartTitle(
            title: SettingEntry.aiOrganization.title,
            icon: Icons.folder_open_outlined,
          ),
          _organizer(settings),
        ],
        SettingPartTitle(
          title: SettingEntry.aiProviders.title,
          icon: Icons.dns_outlined,
        ),
        ListTile(
          leading: const Icon(Icons.add_circle_outline),
          title: Text('Add AI service'.tl),
          subtitle: Text(
            hasProfiles
                ? 'Use an OpenAI-compatible endpoint and a model of your choice.'
                      .tl
                : 'Use an OpenAI-compatible service to identify comic titles and volume numbers.'
                      .tl,
          ),
          trailing: const Icon(Icons.arrow_right),
          onTap: _busy || settings == null ? null : () => _edit(),
        ).markSetting(context, SettingEntry.aiProviders),
        if (settings != null) ...[
          if (hasProfiles) _services(settings),
          _usage(settings),
        ],
      ]),
    );
  }
}
