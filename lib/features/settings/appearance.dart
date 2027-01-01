import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'navigation_visibility_settings.dart';

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    Iterable<Widget> group(List<Widget> rows) => modern
        ? [SettingsPanel(children: rows).toSliver()]
        : rows.map((row) => row.toSliver());

    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(title: Text('Appearance'.tl)),
        SettingPartTitle(title: "Theme".tl, icon: Icons.palette_outlined),
        ...group([
          SelectSetting(
            title: 'Interface style'.tl,
            settingKey: 'interfaceStyle',
            optionTranslation: {'classic': 'Classic'.tl, 'modern': 'Modern'.tl},
            onChanged: App.forceRebuild,
          ),
          SelectSetting(
            title: "Theme Mode".tl,
            settingKey: "theme_mode",
            optionTranslation: {
              "system": "System".tl,
              "light": "Light".tl,
              "dark": "Dark".tl,
            },
            onChanged: () async {
              App.forceRebuild();
            },
          ),
          SelectSetting(
            title: "Theme Color".tl,
            settingKey: "color",
            optionTranslation: {
              "system": "System".tl,
              "red": "Red".tl,
              "pink": "Pink".tl,
              "purple": "Purple".tl,
              "green": "Green".tl,
              "orange": "Orange".tl,
              "blue": "Blue".tl,
            },
            onChanged: () async {
              await App.init();
              App.forceRebuild();
            },
          ),
          ListTile(
            key: const Key('navigation-visibility-settings'),
            title: Text('Navigation entry management'.tl),
            trailing: Icon(modern ? Icons.arrow_right : Icons.chevron_right),
            onTap: () => context.to(() => const NavigationVisibilitySettings()),
          ),
          SelectSetting(
            key: const Key('settings-navigation-position'),
            title: 'Settings position'.tl,
            settingKey: 'settingsNavigationPosition',
            optionTranslation: {
              SettingsNavigationPosition.normal.name: 'Normal position'.tl,
              SettingsNavigationPosition.bottomLeft.name: 'Bottom left'.tl,
            },
          ),
          ListenableBuilder(
            listenable: appdata.settings,
            builder: (context, _) => ListTile(
              key: const Key('show-history-navigation-entry'),
              title: Text('Show history entry'.tl),
              trailing: Select(
                current: (showHistoryNavigationEntry ? 'Show' : 'Hide').tl,
                values: ['Hide'.tl, 'Show'.tl],
                minWidth: 64,
                onTap: (index) {
                  appdata.settings['showHistoryNavigationEntry'] = index == 1;
                  appdata.saveData();
                },
              ),
            ),
          ),
        ]),
        SettingPartTitle(
          title: 'Comic Cards'.tl,
          icon: Icons.grid_view_outlined,
        ),
        ...group([
          SelectSetting(
            title: 'Card style'.tl,
            settingKey: "comicDisplayMode",
            optionTranslation: {"detailed": "Detailed".tl, "brief": "Brief".tl},
          ),
          SliderSetting(
            title: 'Card scale'.tl,
            settingsIndex: "comicTileScale",
            interval: 0.05,
            min: 0.5,
            max: 1.5,
          ),
          SelectSetting(
            title: 'List loading mode'.tl,
            settingKey: "comicListDisplayMode",
            optionTranslation: {
              "paging": "Paging".tl,
              "Continuous": "Continuous".tl,
            },
          ),
        ]),
        SettingPartTitle(title: "Status Badges".tl, icon: Icons.badge_outlined),
        ...group([
          SwitchSetting(
            title: 'Show favorite status'.tl,
            settingKey: "showFavoriteStatusOnTile",
          ),
          SwitchSetting(
            title: 'Show reading history'.tl,
            settingKey: "showHistoryStatusOnTile",
          ),
          SwitchSetting(
            title: 'Show detailed reading progress'.tl,
            settingKey: 'showDetailedReadingProgress',
          ),
          SwitchSetting(
            title: 'Show update status'.tl,
            settingKey: "showUpdateStatusOnTile",
          ),
        ]),
        if (modern) const SliverToBoxAdapter(child: SizedBox(height: 20)),
      ],
    );
  }
}
