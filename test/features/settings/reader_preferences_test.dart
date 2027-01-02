import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/comic_widgets/chapter_order.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';

import '../../widget_test_io.dart';

void main() {
  final settings = appdata.settings;
  late Directory directory;
  late Map<String, dynamic> previous;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp(
      'venera-reading-options-',
    );
    App.dataPath = App.cachePath = directory.path;
    previous = jsonDecode(jsonEncode(appdata.toJson()['settings']));
  });

  setUp(() {
    settings.replaceAll({
      'language': 'en-US',
      'readerMode': 'galleryRightToLeft',
      'showChapterComments': true,
      'showChapterCommentsAtEnd': true,
    });
  });

  tearDownAll(() async {
    settings.replaceAll(previous);
    await directory.delete(recursive: true);
  });

  test('模式、屏幕方向和上级开关共同决定阅读选项的可用性', () {
    bool visible(SettingEntry entry) => entry.readerVisible(
      mode: settings['readerMode'],
      value: settings.getDeviceReaderSetting,
    );
    settings['readerMode'] = 'waterfallTopToBottom';
    settings['eInkRefreshEnabled'] = true;
    expect(visible(SettingEntry.readerScrollSpeed), isTrue);
    expect(visible(SettingEntry.limitImageWidth), isTrue);
    expect(visible(SettingEntry.showChapterDividers), isTrue);
    expect(visible(SettingEntry.showChapterCommentsAtEnd), isFalse);
    expect(visible(SettingEntry.eInkRefreshDuration), isFalse);
    expect(visible(SettingEntry.splitDualPage), isTrue);
    expect(visible(SettingEntry.splitDualPageInvert), isFalse);
    settings['splitDualPage'] = true;
    settings['readerMode'] = 'continuousTopToBottom';
    expect(visible(SettingEntry.splitDualPageInvert), isTrue);
    expect(visible(SettingEntry.showChapterDividers), isFalse);
    settings['readerMode'] = 'continuousRightToLeft';
    expect(visible(SettingEntry.splitDualPage), isFalse);
    expect(visible(SettingEntry.limitImageWidth), isFalse);
    expect(visible(SettingEntry.readerScrollSpeed), isTrue);
    settings['readerMode'] = 'galleryRightToLeft';
    settings['readerScreenPicNumberForLandscape'] = 2;
    expect(visible(SettingEntry.splitDualPage), isTrue);
    expect(visible(SettingEntry.showSingleImageOnFirstPage), isTrue);
    expect(visible(SettingEntry.eInkRefreshInterval), isTrue);
    expect(visible(SettingEntry.showChapterCommentsAtEnd), isTrue);
    settings['readerScreenPicNumberForPortrait'] = 2;
    expect(visible(SettingEntry.splitDualPage), isFalse);
    expect(visible(SettingEntry.splitDualPageInvert), isFalse);
    settings['readerMode'] = 'galleryTopToBottom';
    expect(visible(SettingEntry.showChapterCommentsAtEnd), isFalse);
  });

  testWidgets('单本翻页方式兼容旧开关的优先级，不改写设备和全局偏好', (tester) async {
    settings.setEnabledDeviceSpecificSettings(true);
    settings.setDeviceReaderSetting('reverseTapToTurnPages', true);
    settings.setEnabledComicSpecificSettings('abc', 'source', true);
    settings.setReaderSetting('abc', 'source', 'oneHandedMode', true);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ReaderSettings(comicId: 'abc', comicSource: 'source'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tapMode = find.widgetWithText(Select, 'Tap to turn pages');
    await tester.scrollUntilVisible(tapMode, 280);
    await tester.pumpAndSettle();
    expect(tester.widget<Select>(tapMode).current, 'One-handed mode');

    Future<void> choose(String name) async {
      await tester.tap(find.text('Tap to turn pages'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<int>, name));
      await tester.pumpAndSettle();
      expect(tester.widget<Select>(tapMode).current, name);
    }

    dynamic comic(String key) =>
        settings.getReaderSetting('abc', 'source', key);
    await choose('Off');
    expect(comic('enableTapToTurnPages'), isFalse);
    expect(comic('oneHandedMode'), isTrue);
    await choose('Reverse direction');
    expect(comic('enableTapToTurnPages'), isTrue);
    expect(comic('oneHandedMode'), isFalse);
    expect(comic('reverseTapToTurnPages'), isTrue);
    await choose('Follow reading direction');
    expect(comic('reverseTapToTurnPages'), isFalse);
    expect(settings.getDeviceReaderSetting('reverseTapToTurnPages'), isTrue);
    expect(settings['reverseTapToTurnPages'], isFalse);
    await runWidgetIo(tester, () => appdata.saveData(false));
    expect(tester.takeException(), isNull);
  });

  testWidgets('章节排序共用四档，隐藏章末评论仍保留选择', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: ReaderSettings())),
    );
    await tester.pumpAndSettle();
    final order = find.widgetWithText(Select, 'Chapter order');
    await tester.scrollUntilVisible(order, 280);
    await tester.pumpAndSettle();
    expect(
      tester.widget<Select>(order).values,
      ChapterListOrder.values.map((e) => e.label),
    );
    await tester.tap(find.text('Chapter order'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(PopupMenuItem<int>, 'Volume and chapter descending'),
    );
    await tester.pumpAndSettle();
    expect(ChapterListOrder.current, ChapterListOrder.numberDescending);
    ChapterListOrder.reversedSource.save();
    await tester.pumpAndSettle();
    expect(tester.widget<Select>(order).current, 'Reversed source order');

    final comments = find.widgetWithText(ListTile, 'Show Chapter Comments');
    final toggle = find.descendant(of: comments, matching: find.byType(Switch));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('Show Comments at Chapter End'), findsNothing);
    expect(settings['showChapterCommentsAtEnd'], isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('Show Comments at Chapter End'), findsOneWidget);
    await runWidgetIo(tester, () => appdata.saveData(false));
    expect(tester.takeException(), isNull);
  });
}
