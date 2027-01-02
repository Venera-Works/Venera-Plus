import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_settings.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';

String startupPageTitle(StartupPage? page) => switch (page) {
  StartupPage.home => 'Home'.tl,
  StartupPage.library => 'Library (restore last)'.tl,
  StartupPage.favorites => 'Comic Favorites'.tl,
  StartupPage.browse => 'Explore / Browse'.tl,
  StartupPage.categories => 'Explore / Categories'.tl,
  null => (showHistoryNavigationEntry ? 'Reading Records' : 'Settings').tl,
};

void showStartupPageChange(BuildContext context) {
  context.showMessage(
    message:
        'Startup page changed to @page because the previous page is hidden.'
            .tlParams({'page': startupPageTitle(effectiveStartupPage)}),
  );
}

class NavigationVisibilitySettings extends StatelessWidget {
  const NavigationVisibilitySettings({super.key});

  Widget _entry(BuildContext context, NavigationEntry entry) {
    final setting = SettingEntry.forNavigation(entry);
    return SwitchListTile(
      key: ValueKey('navigation-entry-${entry.name}'),
      title: Text(setting.title),
      value: isNavigationEntryVisible(entry),
      onChanged: (visible) {
        final previous = effectiveStartupPage;
        setNavigationEntryVisible(entry, visible);
        if (!visible && previous != effectiveStartupPage) {
          showStartupPageChange(context);
        }
      },
    ).markSetting(context, setting);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) => SmoothCustomScrollView(
        slivers: settingsSlivers(context, [
          SliverAppbar(
            title: Text(SettingEntry.navigationEntryManagement.title),
          ),
          SettingPartTitle(
            title: 'Primary navigation'.tl,
            icon: Icons.navigation_outlined,
          ),
          _entry(context, NavigationEntry.home),
          _entry(context, NavigationEntry.library),
          _entry(context, NavigationEntry.explore),
          ListTile(title: Text('Settings'.tl)),
          SettingPartTitle(title: 'Home actions'.tl, icon: Icons.tune),
          _entry(context, NavigationEntry.homeDataSync),
          _entry(context, NavigationEntry.homeSearch),
          SettingPartTitle(
            title: 'Library entries'.tl,
            icon: Icons.local_library_outlined,
          ),
          _entry(context, NavigationEntry.libraryFavorites),
          _entry(context, NavigationEntry.libraryLocal),
          _entry(context, NavigationEntry.libraryImageFavorites),
          _entry(context, NavigationEntry.libraryHistory),
          SettingPartTitle(
            title: 'Explore entries'.tl,
            icon: Icons.explore_outlined,
          ),
          _entry(context, NavigationEntry.exploreBrowse),
          _entry(context, NavigationEntry.exploreCategories),
        ]),
      ),
    ),
  );
}
