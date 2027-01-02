import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/settings/comic_cards.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../../widget_test_io.dart';

void main() {
  late Directory root;
  late Map<String, dynamic> previous;
  setUpAll(() {
    root = Directory.systemTemp.createTempSync('direct-open-setting-');
    App.dataPath = App.cachePath = root.path;
    previous = jsonDecode(jsonEncode(appdata.toJson()['settings']));
  });
  tearDownAll(() {
    appdata.settings.replaceAll(previous);
    root.deleteSync(recursive: true);
  });

  test('旧版的四种偏好组合保留原效果，纯本地漫画使用默认打开方式', () {
    final online = ComicType.fromKey('test-source');
    for (final direct in [false, true]) {
      for (final oldAction in ['viewDetail', 'read']) {
        appdata.settings.replaceAll({
          'directOpenComic': direct,
          'onClickFavorite': oldAction,
        });
        final action = FavoriteOpenAction.current;
        expect(action.shouldRead(online), direct || oldAction == 'read');
        expect(action.shouldRead(ComicType.local), direct);
        expect(appdata.settings.containsKey('favoriteOpenDetails'), isFalse);
      }
    }
    appdata.settings.replaceAll(previous);
  });

  test('排除任一收藏打开字段时，同步和导入保留整项本机偏好', () async {
    addTearDown(() => appdata.settings.replaceAll(previous));
    for (final field in ['onClickFavorite', 'favoriteOpenDetails']) {
      appdata.settings['disableSyncFields'] = field;
      appdata.settings['favoriteOpenDetails'] = true;
      appdata.settings['onClickFavorite'] = 'viewDetail';
      final snapshot = appdata.exportSyncSettings();
      expect(snapshot, isNot(contains('favoriteOpenDetails')));
      expect(snapshot, isNot(contains('onClickFavorite')));
      appdata.applySyncSetting('favoriteOpenDetails', false);
      appdata.applySyncSetting('onClickFavorite', 'read');
      expect(FavoriteOpenAction.current, FavoriteOpenAction.details);
      await appdata.syncData({
        'settings': {'onClickFavorite': 'read', 'directOpenComic': true},
      });
      expect(FavoriteOpenAction.current, FavoriteOpenAction.details);
      expect(readComicOnTap, isTrue);
    }
  });

  test('导入旧备份时清除本机详情例外，忽略缺少主字段的标记', () async {
    addTearDown(() => appdata.settings.replaceAll(previous));
    appdata.settings.replaceAll({
      'onClickFavorite': 'viewDetail',
      'favoriteOpenDetails': true,
    });
    await appdata.syncData({
      'settings': {'directOpenComic': true, 'onClickFavorite': 'viewDetail'},
    });
    expect(FavoriteOpenAction.current, FavoriteOpenAction.followDefault);
    expect(
      FavoriteOpenAction.current.shouldRead(ComicType.fromKey('test-source')),
      isTrue,
    );
    await appdata.syncData({
      'settings': {'favoriteOpenDetails': true},
    });
    expect(FavoriteOpenAction.current, FavoriteOpenAction.followDefault);
    await appdata.syncData({
      'settings': {
        'favoriteOpenDetails': true,
        'onClickFavorite': 'viewDetail',
      },
    });
    expect(FavoriteOpenAction.current, FavoriteOpenAction.details);
  });

  test('导入前拒绝类型不符的打开方式，保留原有配置', () async {
    addTearDown(() => appdata.settings.replaceAll(previous));
    appdata.settings.replaceAll({
      'directOpenComic': true,
      'onClickFavorite': 'read',
    });
    await expectLater(
      appdata.syncData({
        'settings': {
          'directOpenComic': false,
          'onClickFavorite': 'viewDetail',
          'favoriteOpenDetails': 'true',
        },
      }),
      throwsFormatException,
    );
    expect(readComicOnTap, isTrue);
    expect(FavoriteOpenAction.current, FavoriteOpenAction.read);
  });

  testWidgets('全局直读和收藏例外独立保存，跟随默认显示实际结果', (tester) async {
    addTearDown(() => appdata.settings.replaceAll(previous));
    appdata.settings['language'] = 'zh-CN';
    appdata.settings['directOpenComic'] = false;
    appdata.settings['onClickFavorite'] = 'viewDetail';
    appdata.settings.setEnabledDeviceSpecificSettings(true);
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{
      'book@source': {'enabled': true, 'directOpenComic': false},
    };
    await AppTranslation.init();
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: ComicCardSettings())),
    );
    final source = ComicType.fromKey('test-source');
    Future<void> choose(String label, String value) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<int>, value));
      await tester.pumpAndSettle();
    }

    expect(find.text('跟随默认（查看详情）'), findsOneWidget);
    await choose('默认打开方式', '直接阅读');
    expect(find.text('跟随默认（直接阅读）'), findsOneWidget);
    expect(FavoriteOpenAction.current.shouldRead(source), isTrue);
    await choose('本地收藏', '查看详情');
    expect(FavoriteOpenAction.current.shouldRead(source), isFalse);
    expect(FavoriteOpenAction.current.shouldRead(ComicType.local), isTrue);
    await runWidgetIo(tester, appdata.waitForQueuedDataSaves);
    expect(
      appdata.settings['deviceSpecificSettings'][appdata.settings['deviceId']],
      isNot(contains('directOpenComic')),
    );
    expect(appdata.settings['directOpenComic'], isTrue);
    expect(
      appdata
          .settings['comicSpecificSettings']['book@source']['directOpenComic'],
      isFalse,
    );
    final saved = jsonDecode(
      File('${root.path}/appdata.json').readAsStringSync(),
    );
    expect(saved['settings']['directOpenComic'], isTrue);
    expect(saved['settings']['favoriteOpenDetails'], isTrue);
    expect(saved['settings']['onClickFavorite'], 'viewDetail');
    await choose('默认打开方式', '查看详情');
    await choose('本地收藏', '直接阅读');
    expect(readComicOnTap, isFalse);
    expect(FavoriteOpenAction.current.shouldRead(source), isTrue);
    expect(FavoriteOpenAction.current.shouldRead(ComicType.local), isFalse);
    await choose('本地收藏', '跟随默认（查看详情）');
    expect(FavoriteOpenAction.current.shouldRead(source), isFalse);
    // 让写入队列回到真实异步区，后续用例无需依赖本用例的模拟时钟。
    await runWidgetIo(tester, () => appdata.saveData(false));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('收藏和阅读记录分别保存布局，切回列表保留上次画廊列数', (tester) async {
    addTearDown(() => appdata.settings.replaceAll(previous));
    appdata.settings['language'] = 'zh-CN';
    appdata.settings['favoritesDisplayMode'] = 'list';
    appdata.settings['historyDisplayMode'] = 'gallery';
    appdata.settings['historyGalleryColumns'] = 4;
    await AppTranslation.init();
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: ComicCardSettings())),
    );
    Future<void> choose(String label, String value) async {
      final title = find.text(label);
      await tester.scrollUntilVisible(
        title,
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(title);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<int>, value));
      await tester.pumpAndSettle();
    }

    await choose('收藏布局', '画廊 · 3 列');
    expect(appdata.settings['favoritesDisplayMode'], 'gallery');
    expect(appdata.settings['favoritesGalleryColumns'], 3);
    expect(appdata.settings['historyGalleryColumns'], 4);
    await choose('阅读记录布局', '画廊 · 自动');
    await choose('收藏布局', '列表');
    await runWidgetIo(tester, appdata.waitForQueuedDataSaves);
    final saved = jsonDecode(
      File('${root.path}/appdata.json').readAsStringSync(),
    )['settings'];
    expect(saved['favoritesDisplayMode'], 'list');
    expect(saved['favoritesGalleryColumns'], 3);
    expect(saved['historyDisplayMode'], 'gallery');
    expect(saved['historyGalleryColumns'], 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
