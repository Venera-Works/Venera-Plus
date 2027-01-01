import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'appearance_preview.dart';
import 'navigation_visibility_settings.dart';

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;

    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Appearance'.tl)),
        SettingPartTitle(title: "Theme".tl, icon: Icons.palette_outlined),
        if (modern) const AppearancePreview(),
        SelectSetting(
          entry: SettingEntry.interfaceStyle,
          settingKey: 'interfaceStyle',
          optionTranslation: {'classic': 'Classic'.tl, 'modern': 'Modern'.tl},
          onChanged: App.forceRebuild,
        ),
        SelectSetting(
          entry: SettingEntry.themeMode,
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
          entry: SettingEntry.themeColor,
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
          title: Text(SettingEntry.navigationEntryManagement.title),
          trailing: Icon(modern ? Icons.arrow_right : Icons.chevron_right),
          onTap: () => context.to(() => const NavigationVisibilitySettings()),
        ).markSetting(context, SettingEntry.navigationEntryManagement),
        SelectSetting(
          key: const Key('settings-navigation-position'),
          entry: SettingEntry.settingsNavigationPosition,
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
            title: Text(SettingEntry.showHistoryEntry.title),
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
        ).markSetting(context, SettingEntry.showHistoryEntry),
        SettingPartTitle(
          title: 'Comic Cards'.tl,
          icon: Icons.grid_view_outlined,
        ),
        SelectSetting(
          entry: SettingEntry.comicDisplayMode,
          settingKey: "comicDisplayMode",
          optionTranslation: {"detailed": "Detailed".tl, "brief": "Brief".tl},
        ),
        SliderSetting(
          entry: SettingEntry.comicTileScale,
          settingsIndex: "comicTileScale",
          interval: 0.05,
          min: 0.5,
          max: 1.5,
        ),
        SelectSetting(
          entry: SettingEntry.comicListDisplayMode,
          settingKey: "comicListDisplayMode",
          optionTranslation: {
            "paging": "Paging".tl,
            "Continuous": "Continuous".tl,
          },
        ),
        SettingPartTitle(title: "Status Badges".tl, icon: Icons.badge_outlined),
        SwitchSetting(
          entry: SettingEntry.showFavoriteStatusOnTile,
          settingKey: "showFavoriteStatusOnTile",
        ),
        SwitchSetting(
          entry: SettingEntry.showHistoryStatusOnTile,
          settingKey: "showHistoryStatusOnTile",
        ),
        SwitchSetting(
          entry: SettingEntry.showDetailedReadingProgress,
          settingKey: 'showDetailedReadingProgress',
        ),
        SwitchSetting(
          entry: SettingEntry.showUpdateStatusOnTile,
          settingKey: "showUpdateStatusOnTile",
        ),
      ]),
    );
  }
}
