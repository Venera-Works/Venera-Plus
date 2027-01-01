import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class NavigationVisibilitySettings extends StatelessWidget {
  const NavigationVisibilitySettings({super.key});

  Widget _entry(NavigationEntry entry, String title) => SwitchListTile(
    key: ValueKey('navigation-entry-${entry.name}'),
    title: Text(title.tl),
    value: isNavigationEntryVisible(entry),
    onChanged: (visible) => setNavigationEntryVisible(entry, visible),
  ).toSliver();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) => SmoothCustomScrollView(
        slivers: [
          SliverAppbar(title: Text('Navigation entry management'.tl)),
          SettingPartTitle(
            title: 'Primary navigation'.tl,
            icon: Icons.navigation_outlined,
          ),
          _entry(NavigationEntry.home, 'Home'),
          _entry(NavigationEntry.library, 'Library'),
          _entry(NavigationEntry.explore, 'Explore'),
          ListTile(title: Text('Settings'.tl)).toSliver(),
          SettingPartTitle(title: 'Home actions'.tl, icon: Icons.tune),
          _entry(NavigationEntry.homeDataSync, 'Data Sync'),
          _entry(NavigationEntry.homeSearch, 'Search'),
          SettingPartTitle(
            title: 'Library entries'.tl,
            icon: Icons.local_library_outlined,
          ),
          _entry(NavigationEntry.libraryFavorites, 'Comic Favorites'),
          _entry(NavigationEntry.libraryLocal, 'Local Comics'),
          _entry(NavigationEntry.libraryImageFavorites, 'Image Favorites'),
          _entry(NavigationEntry.libraryHistory, 'Reading Records'),
          SettingPartTitle(
            title: 'Explore entries'.tl,
            icon: Icons.explore_outlined,
          ),
          _entry(NavigationEntry.exploreBrowse, 'Browse'),
          _entry(NavigationEntry.exploreCategories, 'Categories'),
        ],
      ),
    ),
  );
}
