import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/settings/reader.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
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

  testWidgets('direct opening is a persistent global reading setting', (
    tester,
  ) async {
    appdata.settings['language'] = 'zh-CN';
    appdata.settings['directOpenComic'] = false;
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{
      'book@source': {'enabled': true, 'directOpenComic': false},
    };
    await AppTranslation.init();
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: ReaderSettings(comicId: 'book', comicSource: 'source'),
        ),
      ),
    );
    final setting = find.byWidgetPredicate(
      (widget) =>
          widget is SwitchSetting && widget.settingKey == 'directOpenComic',
    );
    await tester.scrollUntilVisible(setting, 400, maxScrolls: 30);
    await tester.pumpAndSettle();
    expect(find.text('点击漫画直接阅读'), findsOneWidget);
    final configuration = tester.widget<SwitchSetting>(setting);
    expect(configuration.comicId, isNull);
    expect(configuration.useDeviceSettings, isFalse);
    await tester.tap(
      find.descendant(of: setting, matching: find.byType(Switch)),
    );
    await tester.pump();
    await runWidgetIo(tester, () => appdata.saveData(false));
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
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
