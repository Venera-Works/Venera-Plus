import 'appdata.dart';
import 'navigation_settings.dart';

/// These names are persisted entry IDs and remain independent of UI labels.
enum NavigationEntry {
  home,
  library,
  explore,
  homeDataSync,
  homeSearch,
  libraryFavorites,
  libraryLocal,
  libraryImageFavorites,
  libraryHistory,
  exploreBrowse,
  exploreCategories,
}

enum SettingsNavigationPosition { normal, bottomLeft }

const navigationVisibilitySetting = 'navigationVisibility';

SettingsNavigationPosition get settingsNavigationPosition =>
    appdata.settings['settingsNavigationPosition'] == 'bottomLeft'
    ? SettingsNavigationPosition.bottomLeft
    : SettingsNavigationPosition.normal;

bool get showHistoryNavigationEntry =>
    appdata.settings['showHistoryNavigationEntry'] == true;

bool get historyEntryAvailable =>
    showHistoryNavigationEntry ||
    (isNavigationEntryVisible(NavigationEntry.library) &&
        isNavigationEntryVisible(NavigationEntry.libraryHistory));

List<StartupPage> get availableStartupPages => [
  if (isNavigationEntryVisible(NavigationEntry.home)) StartupPage.home,
  if (isNavigationEntryVisible(NavigationEntry.library) &&
      const [
        NavigationEntry.libraryFavorites,
        NavigationEntry.libraryLocal,
        NavigationEntry.libraryImageFavorites,
        NavigationEntry.libraryHistory,
      ].any(isNavigationEntryVisible)) ...[
    StartupPage.library,
    if (isNavigationEntryVisible(NavigationEntry.libraryFavorites))
      StartupPage.favorites,
  ],
  if (isNavigationEntryVisible(NavigationEntry.explore)) ...[
    if (isNavigationEntryVisible(NavigationEntry.exploreBrowse))
      StartupPage.browse,
    if (isNavigationEntryVisible(NavigationEntry.exploreCategories))
      StartupPage.categories,
  ],
];

/// 没有可选启动页时，主界面优先打开独立阅读记录，其次打开设置。
StartupPage? get effectiveStartupPage {
  final pages = availableStartupPages;
  final saved = StartupPage.fromId(appdata.settings['initialPage']);
  return pages.contains(saved) ? saved : pages.firstOrNull;
}

bool isNavigationEntryVisible(NavigationEntry entry) {
  final values = appdata.settings[navigationVisibilitySetting];
  return values is! Map || values[entry.name] != false;
}

Future<void> setNavigationEntryVisible(NavigationEntry entry, bool visible) {
  final previous = effectiveStartupPage;
  final current = appdata.settings[navigationVisibilitySetting];
  final values = current is Map
      ? Map<String, dynamic>.from(current)
      : <String, dynamic>{};
  values[entry.name] = visible;
  appdata.settings[navigationVisibilitySetting] = values;
  final startup = effectiveStartupPage;
  if (!visible && startup != null && startup != previous) {
    appdata.settings['initialPage'] = startup.id;
  }
  return appdata.saveData();
}
