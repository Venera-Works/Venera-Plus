import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/translations.dart';

const favoriteDisplayModeKey = 'favoritesDisplayMode';
const favoriteGalleryColumnsKey = 'favoritesGalleryColumns';

const favoriteDisplayList = 'list';
const favoriteDisplayGallery = 'gallery';

const favoriteGalleryAutoColumns = 0;
const favoriteGalleryMinColumns = 2;
const favoriteGalleryMaxColumns = 6;

bool isFavoriteGalleryMode() {
  return appdata.settings[favoriteDisplayModeKey] == favoriteDisplayGallery;
}

int normalizeFavoriteGalleryColumns(dynamic value) {
  if (value is! num) {
    return favoriteGalleryAutoColumns;
  }
  final columns = value.round();
  if (columns == favoriteGalleryAutoColumns) {
    return favoriteGalleryAutoColumns;
  }
  return columns.clamp(favoriteGalleryMinColumns, favoriteGalleryMaxColumns);
}

int favoriteGalleryColumns() {
  return normalizeFavoriteGalleryColumns(
    appdata.settings[favoriteGalleryColumnsKey],
  );
}

void showComicDisplayMenu(
  BuildContext context, {
  String modeKey = favoriteDisplayModeKey,
  String columnsKey = favoriteGalleryColumnsKey,
}) {
  final gallery = appdata.settings[modeKey] == favoriteDisplayGallery;
  final columns = normalizeFavoriteGalleryColumns(appdata.settings[columnsKey]);
  void save(String key, Object value) {
    appdata.settings[key] = value;
    appdata.saveData();
  }

  final renderBox = context.findRenderObject() as RenderBox;
  final offset = renderBox.localToGlobal(Offset.zero);
  showMenuX(context, offset, [
    MenuEntry(
      icon: gallery ? Icons.view_list : Icons.check,
      text: 'List'.tl,
      onClick: () => save(modeKey, favoriteDisplayList),
    ),
    MenuEntry(
      icon: gallery ? Icons.check : Icons.grid_view,
      text: 'Gallery'.tl,
      onClick: () => save(modeKey, favoriteDisplayGallery),
    ),
    if (gallery) ...[
      MenuEntry(
        icon: columns == favoriteGalleryAutoColumns
            ? Icons.check
            : Icons.auto_awesome_mosaic_outlined,
        text: 'Auto'.tl,
        onClick: () => save(columnsKey, favoriteGalleryAutoColumns),
      ),
      for (
        var count = favoriteGalleryMinColumns;
        count <= favoriteGalleryMaxColumns;
        count++
      )
        MenuEntry(
          icon: columns == count ? Icons.check : Icons.grid_view_outlined,
          text: '@c columns'.tlParams({'c': count}),
          onClick: () => save(columnsKey, count),
        ),
    ],
  ]);
}

class FavoriteDisplayButton extends StatefulWidget {
  const FavoriteDisplayButton({super.key});

  @override
  State<FavoriteDisplayButton> createState() => _FavoriteDisplayButtonState();
}

class _FavoriteDisplayButtonState extends State<FavoriteDisplayButton> {
  @override
  void initState() {
    appdata.settings.addListener(_onSettingsChanged);
    super.initState();
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final gallery = isFavoriteGalleryMode();
    return Button.icon(
      icon: Icon(gallery ? Icons.grid_view : Icons.view_list),
      tooltip: 'Favorite display mode'.tl,
      onPressed: () => showComicDisplayMenu(context),
    );
  }
}
