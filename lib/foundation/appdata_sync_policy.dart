import 'package:venera_plus/network/remote_storage/models.dart';

const appdataPendingOpenListAccountsKey = 'pendingOpenListAccounts';

const appdataSyncIntervalOptions = [5, 15, 30, 60, 180, 360];
const appdataSyncModes = {'manual', 'realtime', 'scheduled'};

String appdataSyncMode(Map<String, dynamic> implicitData) {
  final mode =
      implicitData['webdavSyncMode'] ?? implicitData['webdavSyncTiming'];
  if (mode is String && appdataSyncModes.contains(mode)) return mode;
  return implicitData['webdavAutoSync'] == true ? 'realtime' : 'manual';
}

int appdataSyncIntervalMinutes(Map<String, dynamic> implicitData) {
  final value = implicitData['webdavSyncIntervalMinutes'];
  return value is int && appdataSyncIntervalOptions.contains(value)
      ? value
      : 30;
}

RemoteLocation? parseAppDataRemoteLocation(Object? raw) {
  if (raw is! Map) return null;
  final id = raw['accountId'];
  if (id is! String || id.trim().isEmpty) return null;
  if (raw['directory'] != null && raw['directory'] is! String) return null;
  try {
    return RemoteLocation.fromJson(raw);
  } on FormatException {
    return null;
  }
}

/// 旧版 WebDAV 明文配置只用于迁移，快照通过统一账号和目录传递配置。
const appdataDefaultDisabledSyncFields = <String>{
  'proxy',
  'authorizationRequired',
  'customImageProcessing',
  'webdav',
  'webdavAutoSync',
  'webdavSyncDirection',
  'webdavSyncTiming',
  'webdavSyncPending',
  'webdavSyncLastAttempt',
  'webdavBaselineTarget',
  'webdavLastSyncedRemoteFile',
  'webdavLastSyncedRemoteVersion',
  'webdavLastSyncedRemoteEtag',
  'webdavProxyEnabled',
  'backupWebdav',
  'backupWebdavPath',
  'disableSyncFields',
  'deviceId',
  'interfaceStyle',
  'modernHomeResume',
  'interfaceVolumeKeys',
  'volumeUpLongPressBack',
  'deviceSpecificSettings',
  'lastSyncTime',
  appdataPendingOpenListAccountsKey,
};

const appdataComicLibrarySyncFields = {
  'webdavComicLibrary',
  'webdavComicLibraryPath',
  'webdavComicLibraryAutoSync',
  'webdavComicLibrarySyncIntervalMinutes',
  'remoteLibraries',
};

const appdataObsoleteSyncSetting = 'readLaterFolder';
const appdataObsoleteComicLibrarySyncSetting = 'webdavComicLibrarySyncEnabled';
const appdataObsoleteArchiveSyncSetting = 'backupWebdavSyncEnabled';

/// The concrete record domains used by the sync document.
///
/// Keep this list aligned with record producers across appdata, favorites,
/// history, and sync.
const appdataSyncDomains = <String>{
  'setting',
  'search',
  'cookies',
  'source',
  'sourceSession',
  'folder',
  'favorite',
  'favoriteRole',
  'comicUpdate',
  'history',
  'historyChapter',
  'imageFavorite',
};

/// User-facing sync scope groups and their concrete record domains.
const appdataSyncDomainGroups = <String, Set<String>>{
  'settings': {'setting'},
  'favorites': {'folder', 'favorite', 'favoriteRole', 'comicUpdate'},
  'reading': {'history', 'historyChapter'},
  'images': {'imageFavorite'},
  'search': {'search'},
  'sourceScripts': {'source'},
  'loginStatus': {'cookies', 'sourceSession'},
};

const appdataSyncExcludedDomainsKey = 'syncExcludedDomains';

/// Normalizes exclusions so one disabled member excludes its whole UI group.
Set<String> normalizeAppDataSyncExcludedDomains(Iterable<String> domains) {
  final normalized = <String>{};
  for (final domain in domains) {
    if (!appdataSyncDomains.contains(domain)) {
      throw ArgumentError.value(domain, 'domains', 'Unknown sync domain');
    }
    normalized.add(domain);
  }
  for (final group in appdataSyncDomainGroups.values) {
    if (group.any(normalized.contains)) normalized.addAll(group);
  }
  return normalized;
}

/// Returns valid domain exclusions saved in local-only implicit data.
Set<String> getAppDataSyncExcludedDomains(Map<String, dynamic> implicitData) {
  final value = implicitData[appdataSyncExcludedDomainsKey];
  if (value is! List) return {};
  return normalizeAppDataSyncExcludedDomains(
    value.whereType<String>().where(appdataSyncDomains.contains),
  );
}

/// Whether a concrete record domain is currently included in sync scope.
bool isAppDataSyncDomainEnabled(
  Map<String, dynamic> implicitData,
  String domain,
) {
  if (!appdataSyncDomains.contains(domain)) return false;
  final excluded = implicitData[appdataSyncExcludedDomainsKey];
  if (excluded is! List) return true;
  for (final group in appdataSyncDomainGroups.values) {
    if (!group.contains(domain)) continue;
    for (final item in excluded) {
      if (item is String && group.contains(item)) return false;
    }
    return true;
  }
  return false;
}

/// Resolves a UI group name to its concrete domains.
Set<String> appdataSyncDomainsForGroup(String group) =>
    appdataSyncDomainGroups[group] ?? const {};

/// Whether any concrete domain in a UI group remains enabled.
bool isAppDataSyncGroupEnabled(
  Map<String, dynamic> implicitData,
  String group,
) {
  final domains = appdataSyncDomainsForGroup(group);
  return domains.isNotEmpty &&
      domains.any((domain) => isAppDataSyncDomainEnabled(implicitData, domain));
}

/// Returns roots that this device's settings policy excludes from sync.
Set<String> getDisabledAppDataSyncFields(Map<String, dynamic> settings) {
  final disabled = <String>{
    ...appdataDefaultDisabledSyncFields,
    appdataObsoleteSyncSetting,
    appdataObsoleteComicLibrarySyncSetting,
    appdataObsoleteArchiveSyncSetting,
  };
  final custom = settings['disableSyncFields'];
  if (custom is String) {
    disabled.addAll(
      custom
          .split(',')
          .map((field) => field.trim())
          .where((field) => field.isNotEmpty),
    );
  }
  // 收藏打开方式的旧字段和明确选择详情的标记必须一起排除。
  if (disabled.contains('onClickFavorite') ||
      disabled.contains('favoriteOpenDetails')) {
    disabled.addAll(const ['onClickFavorite', 'favoriteOpenDetails']);
  }
  for (final (words, rules) in const [
    ('blockedWords', 'blockedWordRules'),
    ('blockedCommentWords', 'blockedCommentWordRules'),
  ]) {
    if (disabled.contains(words)) disabled.add(rules);
  }
  // Comic library configuration isn't excluded by root-level policy, even by
  // stale legacy toggles or custom field entries.
  disabled.removeAll(appdataComicLibrarySyncFields);
  return disabled;
}
