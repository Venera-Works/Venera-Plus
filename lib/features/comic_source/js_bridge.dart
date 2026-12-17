import 'package:venera_plus/foundation/js_engine.dart';

import 'source.dart';

void configureComicSourceJsEngineBridge({
  required Object? Function(String key, String dataKey) loadData,
  required void Function(String key, String dataKey, Object? data) saveData,
  required void Function(String key, String dataKey) deleteData,
  required Object? Function(String key, String settingKey) loadSetting,
  required bool Function(String key) isLogged,
}) {
  JsEngine.configureSourceDataBridge(
    JsSourceDataBridge(
      loadData: loadData,
      saveData: saveData,
      deleteData: deleteData,
      loadSetting: loadSetting,
      isLogged: isLogged,
    ),
  );
}

void configureComicSourceJsDataBridge() {
  configureComicSourceJsEngineBridge(
    loadData: _loadSourceData,
    saveData: _saveSourceData,
    deleteData: _deleteSourceData,
    loadSetting: _loadSourceSetting,
    isLogged: _isSourceLogged,
  );
}

/// 仅在同步解析候选脚本期间替换当前 key 的桥接，异步等待前恢复正式桥接。
T withParsingSession<T>(
  String key,
  Map<String, dynamic> data,
  Map<String, Map<String, dynamic>> settings,
  T Function() parse,
) {
  configureComicSourceJsEngineBridge(
    loadData: (source, field) =>
        source == key ? data[field] : _loadSourceData(source, field),
    isLogged: (source) =>
        source == key ? data['account'] != null : _isSourceLogged(source),
    loadSetting: (source, field) {
      if (source != key) return _loadSourceSetting(source, field);
      return data['settings']?[field] ??
          settings[field]?['default'] ??
          (throw 'Setting not found: $field');
    },
    saveData: (source, field, value) {
      if (source == key) {
        data[field] = value;
      } else {
        _saveSourceData(source, field, value);
      }
    },
    deleteData: (source, field) {
      if (source == key) {
        data.remove(field);
      } else {
        _deleteSourceData(source, field);
      }
    },
  );
  try {
    return parse();
  } finally {
    configureComicSourceJsDataBridge();
  }
}

Object? _loadSourceData(String key, String dataKey) {
  return ComicSource.find(key)?.data[dataKey];
}

void _saveSourceData(String key, String dataKey, Object? data) {
  final source = ComicSource.find(key)!;
  if (dataKey == 'account') {
    source.setAccount(data);
  } else {
    source.data[dataKey] = data;
  }
  source.saveData();
}

void _deleteSourceData(String key, String dataKey) {
  final source = ComicSource.find(key);
  if (dataKey == 'account') source?.setAccount(null);
  source?.data.remove(dataKey);
  source?.saveData();
}

Object? _loadSourceSetting(String key, String settingKey) {
  final source = ComicSource.find(key)!;
  return source.data["settings"]?[settingKey] ??
      source.settings?[settingKey]!['default'] ??
      (throw "Setting not found: $settingKey");
}

bool _isSourceLogged(String key) {
  return ComicSource.find(key)!.isLogged;
}
