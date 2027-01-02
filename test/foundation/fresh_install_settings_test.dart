import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/search_history.dart';

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('venera-fresh-settings-');
    App.dataPath = App.cachePath = root.path;
  });
  tearDown(() => root.delete(recursive: true));

  test('全新安装会保存整套初始偏好，重启后保留用户选择', () async {
    await appdata.init();
    final data = File('${root.path}/appdata.json');
    final saved = jsonDecode(await data.readAsString())['settings'] as Map;
    const expected = {
      'interfaceStyle': 'modern',
      'readingFolder': localAllFolderLabel,
      'modernHomeResume': true,
      'directOpenComic': false,
      'onClickFavorite': 'read',
      'readerMode': 'galleryRightToLeft',
      'enablePageAnimation': true,
      'enableDoubleTapToZoom': true,
      'localFavoritesFirst': true,
      'newFavoriteAddTo': 'start',
      'moveFavoriteAfterRead': 'start',
      'defaultSearchTarget': SearchHistoryEntry.aggregatedSourceKey,
      'bangumiAutoSyncEnabled': true,
      'bangumiAutoMetadataScrapeEnabled': true,
    };
    for (final entry in expected.entries) {
      expect(saved, containsPair(entry.key, entry.value));
    }
    expect(FavoriteOpenAction.current, FavoriteOpenAction.read);
    expect(appdata.exportSyncSettings(), isNot(contains('interfaceStyle')));
    expect(appdata.exportSyncSettings(), isNot(contains('modernHomeResume')));
    expect(appdata.exportSyncSettings()['readingFolder'], localAllFolderLabel);
    appdata.settings['readingFolder'] = null;
    appdata.settings['modernHomeResume'] = false;
    appdata.settings['defaultSearchTarget'] = null;
    await appdata.saveData(false);
    await appdata.loadDataForTesting(root.path);
    expect(appdata.settings['readingFolder'], isNull);
    expect(appdata.settings['modernHomeResume'], isFalse);
    expect(appdata.settings['defaultSearchTarget'], isNull);
  });

  for (final file in ['appdata.json', 'appdata.json.bak', 'syncdata.json']) {
    test('从 $file 加载旧配置时不补写新安装偏好', () async {
      await File('${root.path}/$file').writeAsString(
        jsonEncode({
          'settings': {
            'readerMode': 'continuousTopToBottom',
            'enablePageAnimation': false,
            'enableDoubleTapToZoom': false,
            'localFavoritesFirst': false,
            'newFavoriteAddTo': 'end',
            'bangumiAutoSyncEnabled': false,
          },
        }),
      );
      await appdata.loadDataForTesting(root.path);
      final settings = appdata.settings;
      expect(settings['readerMode'], 'continuousTopToBottom');
      expect(settings['enablePageAnimation'], isFalse);
      expect(settings['enableDoubleTapToZoom'], isFalse);
      expect(settings['localFavoritesFirst'], isFalse);
      expect(settings['newFavoriteAddTo'], 'end');
      expect(settings['bangumiAutoSyncEnabled'], isFalse);
      expect(settings['interfaceStyle'], 'classic');
      expect(settings['modernHomeResume'], isFalse);
      expect(settings.containsKey('readingFolder'), isFalse);
      expect(settings['defaultSearchTarget'], isNull);
      expect(settings['moveFavoriteAfterRead'], 'none');
      expect(settings['bangumiAutoMetadataScrapeEnabled'], isFalse);
      expect(FavoriteOpenAction.current, FavoriteOpenAction.followDefault);
    });
  }
}
