import 'appdata.dart';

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

bool isNavigationEntryVisible(NavigationEntry entry) {
  final values = appdata.settings[navigationVisibilitySetting];
  return values is! Map || values[entry.name] != false;
}

Future<void> setNavigationEntryVisible(NavigationEntry entry, bool visible) {
  final current = appdata.settings[navigationVisibilitySetting];
  final values = current is Map
      ? Map<String, dynamic>.from(current)
      : <String, dynamic>{};
  values[entry.name] = visible;
  appdata.settings[navigationVisibilitySetting] = values;
  return appdata.saveData();
}
