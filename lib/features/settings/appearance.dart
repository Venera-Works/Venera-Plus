import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'appearance_preview.dart';
import 'explore_settings.dart';
import 'navigation_visibility_settings.dart';

class AppearanceSettings extends StatelessWidget {
  const AppearanceSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final favorites = LocalFavoritesManager();

    void openNavigationSettings() {
      final request = SettingSearchScope.of(context);
      context.to(
        () => SettingSearchScope(
          request: request,
          child: const NavigationVisibilitySettings(),
        ),
      );
    }

    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Appearance'.tl)),
        SettingPartTitle(title: "Theme".tl, icon: Icons.palette_outlined),
        if (modern) const AppearancePreview(),
        SelectSetting(
          entry: SettingEntry.interfaceStyle,
          settingKey: 'interfaceStyle',
          optionTranslation: {'classic': 'Classic'.tl, 'modern': 'Modern'.tl},
          onChanged: () => App.forceRebuild(themeOnly: true),
        ),
        SelectSetting(
          entry: SettingEntry.themeMode,
          settingKey: "theme_mode",
          optionTranslation: {
            "system": "System".tl,
            "light": "Light".tl,
            "dark": "Dark".tl,
          },
          onChanged: () => App.forceRebuild(themeOnly: true),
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
            App.forceRebuild(themeOnly: true);
          },
        ),
        SettingPartTitle(
          title: 'Navigation'.tl,
          icon: Icons.navigation_outlined,
        ),
        ListTile(
          key: const Key('navigation-visibility-settings'),
          title: Text(SettingEntry.navigationEntryManagement.title),
          trailing: const Icon(Icons.arrow_right),
          onTap: openNavigationSettings,
        ).markSetting(
          context,
          SettingEntry.navigationEntryManagement,
          open: openNavigationSettings,
        ),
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
          builder: (context, _) => Select(
            key: const Key('show-history-navigation-entry'),
            title: Text(SettingEntry.showHistoryEntry.title),
            current: (showHistoryNavigationEntry ? 'Show' : 'Hide').tl,
            values: ['Hide'.tl, 'Show'.tl],
            minWidth: 64,
            onTap: (index) {
              final hidingStartup =
                  index == 0 &&
                  showHistoryNavigationEntry &&
                  effectiveStartupPage == null;
              appdata.settings['showHistoryNavigationEntry'] = index == 1;
              appdata.saveData();
              if (hidingStartup) showStartupPageChange(context);
            },
          ),
        ).markSetting(context, SettingEntry.showHistoryEntry),
        SettingPartTitle(title: 'Home'.tl, icon: Icons.home_outlined),
        ListenableBuilder(
          listenable: Listenable.merge([favorites, appdata.settings]),
          builder: (context, _) {
            final folder = favorites.readingFolder;
            return SettingsRows(
              children: [
                ListTile(
                  title: Text(SettingEntry.homeFolder.title),
                  subtitle: FavoriteFolderTitle(
                    folder == null
                        ? 'None selected'.tl
                        : homeFolderTitle(folder),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (folder != null)
                        IconButton(
                          tooltip: 'Remove from Home Page'.tl,
                          icon: const Icon(Icons.link_off),
                          onPressed: () => favorites.setReadingFolder(null),
                        ),
                      const Icon(Icons.arrow_right),
                    ],
                  ),
                  onTap: () => showReadingFolderSelector(context),
                ).markSetting(context, SettingEntry.homeFolder),
                if (SettingEntry.homeResume.visible(context))
                  SwitchListTile(
                    title: Text(SettingEntry.homeResume.title),
                    value: appdata.settings['modernHomeResume'] == true,
                    onChanged: (value) {
                      appdata.settings['modernHomeResume'] = value;
                      appdata.saveData(false);
                    },
                  ).markSetting(context, SettingEntry.homeResume),
              ],
            );
          },
        ),
        SettingPartTitle(title: 'Explore'.tl, icon: Icons.explore_outlined),
        PopupWindowSetting(
          entry: SettingEntry.explorePages,
          builder: setExplorePagesWidget,
        ),
        PopupWindowSetting(
          entry: SettingEntry.categoryPages,
          builder: setCategoryPagesWidget,
        ),
      ]),
    );
  }
}
