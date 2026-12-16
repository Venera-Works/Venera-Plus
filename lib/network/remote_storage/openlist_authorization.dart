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
