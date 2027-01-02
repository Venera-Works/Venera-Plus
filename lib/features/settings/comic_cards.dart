import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/translations.dart';

class ComicCardSettings extends StatelessWidget {
  const ComicCardSettings({super.key});

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Comic Cards'.tl)),
        SettingPartTitle(
          title: 'Comic taps'.tl,
          icon: Icons.touch_app_outlined,
        ),
        _tapSetting(context, localFavorites: false),
        _tapSetting(context, localFavorites: true),
        SettingPartTitle(title: 'Style'.tl, icon: Icons.grid_view_outlined),
        SelectSetting(
          entry: SettingEntry.comicDisplayMode,
          settingKey: 'comicDisplayMode',
          help:
              'Favorites have their own layout. Gallery columns determine cover size.'
                  .tl,
          optionTranslation: {'detailed': 'Detailed'.tl, 'brief': 'Brief'.tl},
        ),
        SliderSetting(
          entry: SettingEntry.comicTileScale,
          settingsIndex: 'comicTileScale',
          interval: 0.05,
          min: 0.5,
          max: 1.5,
          valueFormatter: (value) => '${(value * 100).round()}%',
        ),
        SelectSetting(
          entry: SettingEntry.comicListDisplayMode,
          settingKey: 'comicListDisplayMode',
          optionTranslation: {
            'paging': 'Paging'.tl,
            'Continuous': 'Continuous'.tl,
          },
        ),
        SettingPartTitle(title: 'Layouts'.tl, icon: Icons.dashboard_outlined),
        _layoutSetting(
          context,
          SettingEntry.favoriteLayout,
          favoriteDisplayModeKey,
          favoriteGalleryColumnsKey,
        ),
        _layoutSetting(
          context,
          SettingEntry.historyLayout,
          'historyDisplayMode',
          'historyGalleryColumns',
        ),
        SettingPartTitle(title: 'Status Badges'.tl, icon: Icons.badge_outlined),
        SwitchSetting(
          entry: SettingEntry.showFavoriteStatusOnTile,
          settingKey: 'showFavoriteStatusOnTile',
        ),
        SwitchSetting(
          entry: SettingEntry.showHistoryStatusOnTile,
          settingKey: 'showHistoryStatusOnTile',
        ),
        SwitchSetting(
          entry: SettingEntry.showDetailedReadingProgress,
          settingKey: 'showDetailedReadingProgress',
          help:
              'Also show chapter and page totals in reading records and progress badges.'
                  .tl,
        ),
        SwitchSetting(
          entry: SettingEntry.showUpdateStatusOnTile,
          settingKey: 'showUpdateStatusOnTile',
        ),
      ]),
    );
  }

  Widget _tapSetting(BuildContext context, {required bool localFavorites}) {
    final entry = localFavorites
        ? SettingEntry.onClickFavorite
        : SettingEntry.directOpenComic;
    return ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) {
        final details = 'View Detail'.tl;
        final read = 'Read directly'.tl;
        final options = [
          if (localFavorites)
            'Follow default (@action)'.tlParams({
              'action': readComicOnTap ? read : details,
            }),
          details,
          read,
        ];
        final selected = localFavorites
            ? FavoriteOpenAction.current.index
            : readComicOnTap
            ? 1
            : 0;
        return LayoutBuilder(
          builder: (context, constraints) => Select(
            title: SettingTitle(
              title: entry.title,
              help: localFavorites
                  ? 'Home favorites use this setting. Online favorites and local-only comics follow the default.'
                        .tl
                  : null,
            ),
            compact: constraints.maxWidth < 450,
            current: options[selected],
            values: options,
            selectedIndex: selected,
            minWidth: 64,
            onTap: (index) {
              if (localFavorites) {
                FavoriteOpenAction.values[index].save();
              } else {
                appdata.settings['directOpenComic'] = index == 1;
                appdata.saveData();
              }
            },
          ),
        );
      },
    ).markSetting(context, entry);
  }

  Widget _layoutSetting(
    BuildContext context,
    SettingEntry entry,
    String modeKey,
    String columnsKey,
  ) {
    return ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) {
        final gallery = 'Gallery'.tl;
        final options = <int?, String>{
          null: 'List'.tl,
          favoriteGalleryAutoColumns: "$gallery · ${'Auto'.tl}",
          for (
            var count = favoriteGalleryMinColumns;
            count <= favoriteGalleryMaxColumns;
            count++
          )
            count: "$gallery · ${'@c columns'.tlParams({'c': count})}",
        };
        final keys = options.keys.toList();
        final selected = appdata.settings[modeKey] == favoriteDisplayGallery
            ? normalizeFavoriteGalleryColumns(appdata.settings[columnsKey])
            : null;
        return LayoutBuilder(
          builder: (context, constraints) => Select(
            title: Text(entry.title),
            compact: constraints.maxWidth < 450,
            current: options[selected],
            values: options.values.toList(),
            selectedIndex: keys.indexOf(selected),
            minWidth: 64,
            onTap: (index) {
              final columns = keys[index];
              if (columns == selected) return;
              if (columns != null) appdata.settings[columnsKey] = columns;
              if (columns == null || selected == null) {
                appdata.settings[modeKey] = columns == null
                    ? favoriteDisplayList
                    : favoriteDisplayGallery;
              }
              appdata.saveData();
            },
          ),
        );
      },
    ).markSetting(context, entry);
  }
}
