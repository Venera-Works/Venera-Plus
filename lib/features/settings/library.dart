import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'explore_settings.dart';
import 'setting_components.dart';

class LibrarySettings extends StatelessWidget {
  const LibrarySettings({super.key});

  Future<void> _cleanUnavailableFavorites(BuildContext context) async {
    final favorites = LocalFavoritesManager();
    bool unavailable(FavoriteItem comic) => comic.type == ComicType.local
        ? LocalManager().find(comic.id, comic.type) == null
        : comic.type.comicSource == null;

    final candidates = favorites.allComics().where(unavailable).toList();
    if (candidates.isEmpty) {
      context.showMessage(message: 'No unavailable favorites to delete.'.tl);
      return;
    }
    await showConfirmDialog(
      context: context,
      title: SettingEntry.cleanUnavailableLocalFavorites.title,
      content:
          'Delete @count unavailable favorite items? Source availability is based on the comic sources currently loaded.'
              .tlParams({'count': candidates.length}),
      confirmText: 'Delete',
      btnColor: context.colorScheme.error,
      onConfirm: () {
        final byFolder = <String, List<FavoriteItem>>{};
        final folders = favorites.folderNames.toSet();
        var count = 0;
        for (final comic in candidates) {
          if (!folders.contains(comic.folder) ||
              !unavailable(comic) ||
              !favorites.comicExists(comic.folder, comic.id, comic.type)) {
            continue;
          }
          (byFolder[comic.folder] ??= []).add(comic);
          count++;
        }
        byFolder.forEach(favorites.batchDeleteComics);
        if (context.mounted) {
          context.showMessage(
            message: 'Deleted @a favorite items'.tlParams({'a': count}),
          );
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Library'.tl)),
        SettingPartTitle(
          title: 'Favorites panel'.tl,
          icon: Icons.favorite_border,
        ),
        SwitchSetting(
          entry: SettingEntry.localFavoritesFirst,
          settingKey: 'localFavoritesFirst',
        ),
        SwitchSetting(
          entry: SettingEntry.autoCloseFavoritePanel,
          settingKey: 'autoCloseFavoritePanel',
        ),
        SettingPartTitle(
          title: 'Manage favorites'.tl,
          icon: Icons.folder_outlined,
        ),
        SelectSetting(
          entry: SettingEntry.quickFavorite,
          settingKey: 'quickFavorite',
          help:
              'Long press on the favorite button to quickly add to this folder'
                  .tl,
          optionTranslation: {
            for (final folder in LocalFavoritesManager().folders)
              folder.name: folder.path,
          },
        ),
        SelectSetting(
          entry: SettingEntry.newFavoriteAddTo,
          settingKey: 'newFavoriteAddTo',
          optionTranslation: {
            'start': 'Top of list'.tl,
            'end': 'Bottom of list'.tl,
          },
        ),
        SelectSetting(
          entry: SettingEntry.moveFavoriteAfterRead,
          settingKey: 'moveFavoriteAfterRead',
          optionTranslation: {
            'none': 'Keep position'.tl,
            'start': 'Move to top'.tl,
            'end': 'Move to bottom'.tl,
          },
        ),
        PopupWindowSetting(
          entry: SettingEntry.networkFavoritePages,
          builder: setFavoritesPagesWidget,
        ),
        ListTile(
          title: Text(SettingEntry.cleanUnavailableLocalFavorites.title),
          trailing: FilledButton.tonal(
            style: actionButtonStyle,
            onPressed: () => _cleanUnavailableFavorites(context),
            child: Text('Delete'.tl),
          ),
        ).markSetting(context, SettingEntry.cleanUnavailableLocalFavorites),
        SettingPartTitle(title: 'Reading Records'.tl, icon: Icons.history),
        SliderSetting(
          entry: SettingEntry.historyRetentionDays,
          settingsIndex: 'historyRetentionDays',
          interval: 7,
          min: 0,
          max: 182,
          valueFormatter: (value) => value.round() == 0
              ? 'Keep forever'.tl
              : '@days days'.tlParams({'days': value.round()}),
          onCommit: (value) async {
            final retentionDays = value.round();
            final previousDays =
                (appdata.settings['historyRetentionDays'] as num).round();
            if (retentionDays == previousDays) return;
            final shouldClear =
                retentionDays > 0 &&
                (previousDays == 0 || retentionDays < previousDays);
            if (shouldClear) {
              var confirmed = false;
              await showConfirmDialog(
                context: context,
                title: 'Clear History'.tl,
                content:
                    'History records older than @days days will be permanently deleted.'
                        .tlParams({'days': retentionDays}),
                btnColor: context.colorScheme.error,
                onConfirm: () => confirmed = true,
              );
              if (!confirmed || !context.mounted) return;
            }
            appdata.settings['historyRetentionDays'] = retentionDays;
            await appdata.saveData();
            if (shouldClear) {
              HistoryManager().clearExpiredHistory(retentionDays);
            }
          },
        ),
      ]),
    );
  }
}
