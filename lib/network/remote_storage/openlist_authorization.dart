const openListSupportedDrivers = <String>{
  'BaiduNetdisk',
  'Quark',
  '115 Open',
  '123 Open',
  'Onedrive',
  'GoogleDrive',
};

const openListLoginDrivers = <String, String>{
  '115 Open': '115cloud_go',
  '123 Open': '123cloud_oa',
  'BaiduNetdisk': 'baiduyun_go',
  'Onedrive': 'onedrive_pr',
  'GoogleDrive': 'googleui_go',
};

/// 将回调和已保存的授权统一为 OpenList 各驱动实际使用的字段名。
Map<String, dynamic> normalizeOpenListAuthorization(
  Map<String, dynamic> source, {
  required String driver,
}) {
  if (!openListSupportedDrivers.contains(driver)) {
    throw ArgumentError.value(driver, 'driver', 'Unsupported OpenList driver');
  }
  final value = <String, dynamic>{...source};
  if (driver == 'Quark') {
    _move(value, 'Cookie', 'cookie');
    return value;
  }
  final callbackDriver = value.remove('driver') ?? value['driver_txt'];
  if (callbackDriver is String && callbackDriver.isNotEmpty) {
    value['driver_txt'] = callbackDriver;
  }
  _move(value, 'AccessToken', 'access_token');
  _move(value, 'RefreshToken', 'refresh_token');
  _move(value, 'ClientID', 'client_id');
  _move(value, 'ClientSecret', 'client_secret');
  _move(value, 'client_uid', 'client_id');
  _move(value, 'client_key', 'client_secret');
  if (driver != '115 Open') value['use_online_api'] ??= true;
  if (driver == '123 Open') {
    _move(value, 'access_token', 'AccessToken');
    _move(value, 'refresh_token', 'RefreshToken');
    _move(value, 'client_id', 'ClientID');
    _move(value, 'client_secret', 'ClientSecret');
    value['driver_txt'] ??= '123cloud_oa';
    if (!source.containsKey('use_online_api') &&
        (value['ClientID'] ?? '') != '' &&
        (value['ClientSecret'] ?? '') != '') {
      // 早期 123 客户端凭据模式没有在线刷新开关。
      value.remove('use_online_api');
    }
    value['server_use'] ??= true;
    return value;
  }
  if (driver == 'BaiduNetdisk') {
    // 百度驱动未给 AccessToken 指定 JSON 标签，刷新令牌则使用 refresh_token。
    _move(value, 'access_token', 'AccessToken');
    return value;
  }
  return value;
}

/// 可同步的授权历史。设备本地的条件写序号不参与排序。
typedef AuthorizationHistory = ({String version, List<String> parents});

AuthorizationHistory? authorizationHistory(Map<String, dynamic> value) {
  final version = value['auth_version'];
  final parents = value['auth_parents'] ?? const [];
  if (version is! String ||
      version.trim().isEmpty ||
      parents is! List ||
      parents.length > 8 ||
      parents.any(
        (item) => item is! String || item.trim().isEmpty || item == version,
      ) ||
      parents.toSet().length != parents.length) {
    return null;
  }
  return (version: version, parents: parents.cast<String>());
}

/// 返回 1 表示候选为后代，-1 为祖先，0 为同版、分叉或损坏，null 表示需要兼容旧时间。
int? compareAuthorizationHistory(
  Map<String, dynamic> current,
  Map<String, dynamic> candidate,
) {
  final a = authorizationHistory(current);
  final b = authorizationHistory(candidate);
  bool malformed(Map<String, dynamic> raw) =>
      raw.containsKey('auth_version') || raw.containsKey('auth_parents');
  if ((a == null && malformed(current)) ||
      (b == null && malformed(candidate))) {
    return 0;
  }
  if (a == null || b == null) return null;
  if (a.version == b.version) return 0;
  final newer = b.parents.contains(a.version);
  final older = a.parents.contains(b.version);
  if (newer && older) return 0;
  if (newer) return 1;
  if (older) return -1;
  if (a.parents.any(b.parents.contains)) return 0;
  return null;
}

void _move(Map<String, dynamic> value, String source, String destination) {
  if (source == destination) {
    return;
  }
  final token = value.remove(source);
  if (token != null &&
      token != '' &&
      (value[destination] == null || value[destination] == '')) {
    value[destination] = token;
  }
}
