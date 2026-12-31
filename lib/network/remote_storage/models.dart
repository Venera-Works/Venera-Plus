import 'dart:convert';

enum StorageBackend { webdav, openlist }

enum StorageAuthorizationStatus { unknown, valid, invalid }

class StorageAccount {
  const StorageAccount({
    required this.id,
    required this.backend,
    required this.driver,
    required this.name,
    required this.authorization,
    this.oauthCallbackUrl = '',
    this.status = StorageAuthorizationStatus.unknown,
    this.statusMessage,
    this.authUnconfirmed = false,
    this.authExchangeId = '',
    this.authExchangeSettled = false,
  });

  final String id;
  final StorageBackend backend;
  final String driver;
  final String name;
  final Map<String, dynamic> authorization;
  final String oauthCallbackUrl;
  final StorageAuthorizationStatus status;
  final String? statusMessage;
  // 仅描述当前授权，不能作为驱动参数传给 Core。
  final bool authUnconfirmed;
  final String authExchangeId;
  final bool authExchangeSettled;

  bool _sameAuthorization(Map<String, dynamic>? next) =>
      next == null ||
      identical(next, authorization) ||
      (next['auth_version'] != null &&
          next['auth_version'] == authorization['auth_version'] &&
          (next['refresh_token'] ?? next['RefreshToken']) ==
              (authorization['refresh_token'] ??
                  authorization['RefreshToken']));

  bool get isConfigured => id.isNotEmpty && driver.isNotEmpty;
  bool get authorizationIsKnownInvalid =>
      status == StorageAuthorizationStatus.invalid;

  StorageAccount copyWith({
    String? id,
    String? name,
    Map<String, dynamic>? authorization,
    String? oauthCallbackUrl,
    StorageAuthorizationStatus? status,
    String? statusMessage,
    bool clearStatusMessage = false,
    bool? authUnconfirmed,
    String? authExchangeId,
    bool? authExchangeSettled,
  }) => StorageAccount(
    id: id ?? this.id,
    backend: backend,
    driver: driver,
    name: name ?? this.name,
    authorization: authorization ?? this.authorization,
    oauthCallbackUrl: oauthCallbackUrl ?? this.oauthCallbackUrl,
    status: status ?? this.status,
    authUnconfirmed:
        authUnconfirmed ??
        (this.authUnconfirmed && _sameAuthorization(authorization)),
    authExchangeId:
        authExchangeId ??
        (_sameAuthorization(authorization) ? this.authExchangeId : ''),
    authExchangeSettled:
        authExchangeSettled ??
        (authUnconfirmed != true &&
            _sameAuthorization(authorization) &&
            this.authExchangeSettled),
    statusMessage: clearStatusMessage
        ? null
        : statusMessage ?? this.statusMessage,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'backend': backend.name,
    'driver': driver,
    'name': name,
    'authorization': authorization,
    if (oauthCallbackUrl.isNotEmpty) 'oauthCallbackUrl': oauthCallbackUrl,
    'status': status.name,
    if (authUnconfirmed) 'auth_unconfirmed': true,
    if (authExchangeId.isNotEmpty) ...{
      'auth_exchange_id': authExchangeId,
      'auth_exchange_settled': authExchangeSettled && !authUnconfirmed,
    },
    if (statusMessage != null) 'statusMessage': statusMessage,
  };

  factory StorageAccount.fromJson(Map<Object?, Object?> json) {
    final backend = _enumByName(
      StorageBackend.values,
      json['backend'] as String?,
    );
    final status = _enumByName(
      StorageAuthorizationStatus.values,
      json['status'] as String?,
    );
    final exchange = json['auth_exchange_id'] is String
        ? (json['auth_exchange_id'] as String).trim()
        : '';
    final unconfirmed =
        json['auth_unconfirmed'] == true ||
        json['refresh_error_code'] == 'auth_refresh_uncertain' ||
        json['persisted'] == false ||
        json['auth_state'] == 'pending';
    return StorageAccount(
      id: json['id'] as String? ?? '',
      backend: backend ?? StorageBackend.openlist,
      driver: json['driver'] as String? ?? '',
      name: json['name'] as String? ?? '',
      authorization: _jsonMap(json['authorization']),
      oauthCallbackUrl: json['oauthCallbackUrl'] as String? ?? '',
      status: status ?? StorageAuthorizationStatus.unknown,
      authExchangeId: exchange,
      authExchangeSettled:
          exchange.isNotEmpty &&
          json['auth_exchange_settled'] == true &&
          !unconfirmed,
      authUnconfirmed: unconfirmed,
      statusMessage: json['statusMessage'] as String?,
    );
  }

  @override
  String toString() => jsonEncode({
    'id': id,
    'backend': backend.name,
    'driver': driver,
    'name': name,
  });
}

T? _enumByName<T extends Enum>(Iterable<T> values, String? name) {
  for (final value in values) {
    if (value.name == name) return value;
  }
  return null;
}

class RemoteLocation {
  const RemoteLocation({required this.accountId, required this.directory});

  final String accountId;
  final String directory;

  RemoteLocation normalized() => RemoteLocation(
    accountId: accountId,
    directory: normalizeRemoteDirectory(directory),
  );

  Map<String, dynamic> toJson() => {
    'accountId': accountId,
    'directory': normalizeRemoteDirectory(directory),
  };

  factory RemoteLocation.fromJson(Map<Object?, Object?> json) => RemoteLocation(
    accountId: json['accountId'] as String? ?? '',
    directory: json['directory'] as String? ?? '/',
  ).normalized();
}

class RemoteLibrary {
  const RemoteLibrary({
    required this.id,
    required this.sourceKey,
    required this.accountId,
    required this.directories,
    required this.name,
    this.autoRefresh = true,
    this.refreshIntervalMinutes = 360,
  });

  final String id;
  final String sourceKey;
  final String accountId;
  final List<String> directories;
  final String name;
  final bool autoRefresh;
  final int refreshIntervalMinutes;

  static bool defaultAutoRefresh(StorageAccount? account) =>
      account?.backend != StorageBackend.openlist ||
      account?.driver != '115 Open';

  RemoteLibrary normalized() => RemoteLibrary(
    id: id,
    sourceKey: sourceKey,
    accountId: accountId,
    directories: normalizeRemoteDirectories(directories),
    name: name,
    autoRefresh: autoRefresh,
    refreshIntervalMinutes: refreshIntervalMinutes,
  );

  RemoteLibrary copyWith({
    List<String>? directories,
    String? name,
    bool? autoRefresh,
    int? refreshIntervalMinutes,
  }) => RemoteLibrary(
    id: id,
    sourceKey: sourceKey,
    accountId: accountId,
    directories: directories ?? this.directories,
    name: name ?? this.name,
    autoRefresh: autoRefresh ?? this.autoRefresh,
    refreshIntervalMinutes:
        refreshIntervalMinutes ?? this.refreshIntervalMinutes,
  ).normalized();

  Map<String, dynamic> toJson() => {
    'id': id,
    'sourceKey': sourceKey,
    'accountId': accountId,
    'directories': normalizeRemoteDirectories(directories),
    'name': name,
    'autoRefresh': autoRefresh,
    'refreshIntervalMinutes': refreshIntervalMinutes,
  };

  // Migration still needs sparse account references. Opening a library
  // requires a complete identity and at least one directory.
  bool get _mountable =>
      id.trim().isNotEmpty &&
      sourceKey.trim().isNotEmpty &&
      accountId.trim().isNotEmpty &&
      directories.isNotEmpty;

  static RemoteLibrary? _tryRead(Object? row) {
    if (row is! Map) return null;
    // Normalizing an empty directory would silently widen it to the root.
    // Reject the whole malformed row rather than editing a partial path list.
    final paths = row['directories'];
    if (paths is List &&
        paths.any((path) => path is! String || path.trim().isEmpty)) {
      return null;
    }
    try {
      return RemoteLibrary.fromJson(row);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  static List<RemoteLibrary> readList(
    Object? raw, {
    bool mountableOnly = false,
  }) {
    if (raw is! List) return const [];
    final seen = <String>{};
    return [
      for (final row in raw)
        if (_tryRead(row) case final library?)
          if (!mountableOnly || library._mountable && seen.add(library.id))
            library,
    ];
  }

  // Mutate only complete, matching rows. Unknown entries can include a newer
  // schema or a partial migration with the same id as an active library.
  static List<Object?> updateList(
    Object? raw,
    String id,
    RemoteLibrary? value,
  ) {
    if (raw != null && raw is! List) {
      throw const FormatException('Invalid remote library settings');
    }
    final result = <Object?>[];
    var replaced = false;
    for (final row in raw as List? ?? const []) {
      if (row is Map && row['id'] == id && _tryRead(row)?._mountable == true) {
        if (!replaced && value != null) result.add(value.toJson());
        replaced = true;
      } else {
        result.add(row);
      }
    }
    if (!replaced && value != null) result.add(value.toJson());
    return result;
  }

  factory RemoteLibrary.fromJson(Map<Object?, Object?> json) => RemoteLibrary(
    id: json['id'] as String? ?? '',
    sourceKey: json['sourceKey'] as String? ?? '',
    accountId: json['accountId'] as String? ?? '',
    directories: (json['directories'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    name: json['name'] as String? ?? '',
    autoRefresh: json['autoRefresh'] != false,
    refreshIntervalMinutes:
        (json['refreshIntervalMinutes'] as num?)?.toInt() ?? 360,
  ).normalized();
}

String normalizeRemoteDirectory(String value) {
  final segments = value
      .trim()
      .replaceAll('\\', '/')
      .split('/')
      .where((item) => item.isNotEmpty && item != '.')
      .toList();
  if (segments.any((item) => item == '..')) {
    throw const FormatException('Invalid remote directory path');
  }
  return segments.isEmpty ? '/' : '/${segments.join('/')}/';
}

List<String> normalizeRemoteDirectories(Iterable<String> directories) {
  final result = <String>[];
  final seen = <String>{};
  for (final directory in directories) {
    final normalized = normalizeRemoteDirectory(directory);
    if (seen.add(normalized)) result.add(normalized);
  }
  return result;
}

Map<String, dynamic> _jsonMap(Object? value) {
  if (value is! Map) return const {};
  return value.map((key, item) => MapEntry('$key', item));
}
