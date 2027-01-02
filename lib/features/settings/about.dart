import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/app_update/app_update.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class AboutSettings extends StatefulWidget {
  const AboutSettings({super.key});

  @override
  State<AboutSettings> createState() => _AboutSettingsState();
}

class _AboutSettingsState extends State<AboutSettings> {
  bool isCheckingUpdate = false;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final text = Theme.of(context).textTheme;
    const icon = Image(
      image: AssetImage("assets/app_icon.png"),
      filterQuality: FilterQuality.medium,
    );
    final description =
        "VeneraPlus is a free and open-source app for comic reading.".tl;
    final checkTitle = Text(SettingEntry.checkForUpdates.title);
    final checkButton = FilledButton(
      style: modern == null ? actionButtonStyle : null,
      onPressed: isCheckingUpdate
          ? null
          : () async {
              setState(() => isCheckingUpdate = true);
              try {
                await appUpdatePrompt.check();
              } finally {
                if (mounted) setState(() => isCheckingUpdate = false);
              }
            },
      child: ButtonLoadingContent(
        isLoading: isCheckingUpdate,
        child: Text("Check".tl),
      ),
    );
    final updates = [
      ListTile(
        title: modern == null
            ? checkTitle
            : OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                overflowAlignment: OverflowBarAlignment.end,
                spacing: 12,
                children: [checkTitle, checkButton],
              ),
        trailing: modern == null ? checkButton : null,
      ).markSetting(context, SettingEntry.checkForUpdates),
      SwitchSetting(
        entry: SettingEntry.checkUpdateOnStart,
        settingKey: "checkUpdateOnStart",
      ),
      SelectSetting(
        entry: SettingEntry.appUpdateChannel,
        settingKey: 'appUpdateChannel',
        optionTranslation: {'stable': 'Stable'.tl, 'beta': 'Beta'.tl},
      ),
      SelectSetting(
        entry: SettingEntry.appDownloadChannel,
        settingKey: 'appDownloadChannel',
        optionTranslation: const {'github': 'GitHub', 'gitee': 'Gitee'},
      ),
    ];
    final links = [
      ListTile(
        title: Text(SettingEntry.changelog.title),
        trailing: const Icon(Icons.arrow_right),
        onTap: () => context.to(() => const ChangelogPage()),
      ).markSetting(context, SettingEntry.changelog),
      ListTile(
        title: Text(SettingEntry.github.title),
        trailing: const Icon(Icons.open_in_new),
        onTap: () {
          launchUrlString("https://github.com/Venera-Works/Venera-Plus");
        },
      ).markSetting(context, SettingEntry.github),
    ];
    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(title: Text("About".tl)),
        if (modern != null) ...[
          const SizedBox(height: 16).toSliver(),
          SettingsPanel(
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(modern.panelRadius),
                      child: const SizedBox.square(dimension: 64, child: icon),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 10,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text('VeneraPlus', style: text.titleLarge),
                              Text('V${App.version}', style: text.labelLarge),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            description,
                            style: text.bodyMedium?.copyWith(
                              color: context.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ).toSliver(),
          const SizedBox(height: 16).toSliver(),
          SettingsPanel(children: updates).toSliver(),
          const SizedBox(height: 16).toSliver(),
          SettingsPanel(children: links).toSliver(),
          const SizedBox(height: 20).toSliver(),
        ] else ...[
          SizedBox(
            height: 112,
            width: double.infinity,
            child: Center(
              child: Container(
                width: 112,
                height: 112,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(136),
                ),
                clipBehavior: Clip.antiAlias,
                child: icon,
              ),
            ),
          ).paddingTop(16).toSliver(),
          Column(
            children: [
              const SizedBox(height: 8),
              Text("V${App.version}", style: const TextStyle(fontSize: 16)),
              Text(description),
              const SizedBox(height: 8),
            ],
          ).toSliver(),
          for (final row in [...updates, ...links]) row.toSliver(),
        ],
      ],
    );
  }
}

class ChangelogPage extends StatefulWidget {
  const ChangelogPage({super.key});

  @override
  State<ChangelogPage> createState() => _ChangelogPageState();
}

class _ChangelogPageState extends State<ChangelogPage> {
  late final Future<List<String>> _changelog = rootBundle
      .loadString("CHANGELOG.md")
      .then((data) => data.split(RegExp(r'(?=^## )', multiLine: true)));

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final modern = context.modernTheme != null;
    return Material(
      child: SelectionArea(
        child: SmoothCustomScrollView(
          slivers: [
            SelectionContainer.disabled(
              child: SliverAppbar(title: Text("Changelog".tl)),
            ),
            FutureBuilder(
              future: _changelog,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: Text("Error".tl)),
                  );
                }
                if (!snapshot.hasData) {
                  return const SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                final sections = snapshot.data!
                    .where((section) => section.trim().isNotEmpty)
                    .toList();
                final styleSheet = MarkdownStyleSheet.fromTheme(theme).copyWith(
                  p: theme.textTheme.bodyMedium?.copyWith(
                    height: modern ? 1.55 : 1.35,
                  ),
                  h1: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                  h2: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                  h3: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: modern ? colorScheme.primary : null,
                  ),
                  code: theme.textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    color: colorScheme.onSecondaryContainer,
                    backgroundColor: colorScheme.secondaryContainer,
                  ),
                );
                return SliverPadding(
                  padding: const EdgeInsets.all(16),
                  sliver: SliverList.separated(
                    itemCount: sections.length,
                    itemBuilder: (context, index) => PageContent(
                      child: ModernPanel(
                        margin: EdgeInsets.zero,
                        padding: const EdgeInsets.all(18),
                        child: MarkdownBody(
                          data: sections[index],
                          styleSheet: styleSheet,
                        ),
                      ),
                    ),
                    separatorBuilder: (context, index) =>
                        SizedBox(height: modern ? 14 : styleSheet.blockSpacing),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
