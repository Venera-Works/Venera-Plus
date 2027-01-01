import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../../../widget_test_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String databasePath;
  late String source;
  late LocalFavoritesManager favorites;
  late LocalManager local;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const selector = MethodChannel('plugins.flutter.io/file_selector');
  const directoryPicker = MethodChannel('venera/method_channel');
  final defaultFolder = '(EhViewer)Default'.tl;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('ehviewer-import-');
    App.dataPath = root.path;
    App.cachePath = (Directory(p.join(root.path, 'cache'))..createSync()).path;
    databasePath = p.join(root.path, 'downloads.db');
    source = p.join(root.path, 'source');
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    local = LocalManager();
    await local.init();
    favorites = LocalFavoritesManager();
    await favorites.init(reconcileReadingBinding: false);
    messenger.setMockMethodCallHandler(
      selector,
      (call) async => switch (call.method) {
        'openFile' => [databasePath],
        'getDirectoryPath' => source,
        _ => throw UnimplementedError(call.method),
      },
    );
    messenger.setMockMethodCallHandler(
      directoryPicker,
      (call) async => call.method == 'getDirectoryPath' ? source : null,
    );
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(selector, null);
    messenger.setMockMethodCallHandler(directoryPicker, null);
    await favorites.waitForPendingReads();
    favorites.close();
    LocalFavoritesManager.cache = null;
    await local.pendingDownloadTaskWrites;
    LocalManager.resetForTesting();
    root.deleteSync(recursive: true);
  });

  void seed({String label = 'Next', bool invalidSecond = false}) {
    final page = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==',
    );
    for (final name in ['first', 'second']) {
      Directory(p.join(source, name)).createSync(recursive: true);
      File(p.join(source, name, '1.png')).writeAsBytesSync(page);
    }
    final db = sqlite3.open(databasePath);
    try {
      db.execute('''
        CREATE TABLE DOWNLOAD_LABELS (LABEL TEXT, TIME INTEGER);
        CREATE TABLE DOWNLOAD_DIRNAME (GID INTEGER, DIRNAME TEXT);
        CREATE TABLE DOWNLOADS (GID INTEGER, TITLE TEXT, TITLE_JPN TEXT,
          TIME INTEGER, CATEGORY INTEGER, LABEL TEXT, STATE INTEGER);
        INSERT INTO DOWNLOAD_DIRNAME VALUES (1, 'first'), (2, 'second');
        INSERT INTO DOWNLOADS VALUES (1, 'First', NULL, 1, 2, NULL, 3);
      ''');
      db.execute('INSERT INTO DOWNLOAD_LABELS VALUES (?, 1)', [label]);
      db.execute(
        "INSERT INTO DOWNLOADS VALUES (2, 'Second', NULL, ?, 2, ?, 3)",
        [invalidSecond ? null : 2, label],
      );
    } finally {
      db.close();
    }
  }

  Future<bool> importBooks(
    WidgetTester tester, {
    VoidCallback? onSecond,
  }) async {
    await tester.pumpWidget(
      MaterialApp(navigatorKey: App.rootNavigatorKey, home: const SizedBox()),
    );
    late bool result;
    await runWidgetIo(tester, () async {
      final io = Zone.current;
      result = await IOOverrides.runZoned(
        () => const ImportComic(copyToLocal: false).ehViewer(),
        createDirectory: (path) {
          if (p.equals(path, p.join(source, 'second'))) onSecond?.call();
          return io.run(() => Directory(path));
        },
      );
    });
    await tester.pumpAndSettle();
    return result;
  }

  testWidgets('含英文单引号的标签与默认分组分别完整导入', (tester) async {
    const label = "Reader's Picks";
    seed(label: label);
    final cacheFile = File(p.join(App.cachePath, 'downloads.db'))
      ..writeAsStringSync('保留');
    expect(await importBooks(tester), isTrue);
    expect(favorites.getFolderComics(defaultFolder).single.name, 'First');
    expect(favorites.getFolderComics('(EhViewer)$label').single.name, 'Second');
    expect(cacheFile.readAsStringSync(), '保留');
    expect(File(databasePath).existsSync(), isTrue);
  });

  testWidgets('最后一组扫描时关闭对话框，不留下已扫描分组或漫画', (tester) async {
    seed();
    final existing = favorites.createFolder('(EhViewer)Next');
    final id = favorites.getFolderId(existing);
    List<String>? duringScan;
    final result = await importBooks(
      tester,
      onSecond: () {
        if (duringScan != null) return;
        duringScan = favorites.folderNames;
        App.rootNavigatorKey.currentState!.pop();
      },
    );
    expect(duringScan, [existing]);
    expect(result, isFalse);
    expect(favorites.folderNames, [existing]);
    expect(favorites.getFolderId(existing), id);
    expect(local.findByName('First'), isNull);
    expect(local.findByName('Second'), isNull);
  });

  testWidgets('后一组记录损坏时停止扫描，先前的有效组也不登记', (tester) async {
    seed(invalidSecond: true);
    expect(await importBooks(tester), isFalse);
    expect(favorites.folderNames, isEmpty);
    expect(local.findByName('First'), isNull);
    expect(local.findByName('Second'), isNull);
  });

  for (final existing in [false, true]) {
    testWidgets('分组首本登记失败时${existing ? '保留已有' : '移除新建'}空分类和保留成功项', (
      tester,
    ) async {
      seed();
      const folder = '(EhViewer)Next';
      if (existing) favorites.createFolder(folder);
      final originalId = favorites.getFolderId(folder);
      final db = sqlite3.open(p.join(root.path, 'local.db'));
      try {
        db.execute('''
          CREATE TRIGGER reject_second BEFORE INSERT ON comics
          WHEN NEW.title = 'Second'
          BEGIN SELECT RAISE(ABORT, '拒绝登记第二本'); END;
        ''');
      } finally {
        db.close();
      }
      expect(await importBooks(tester), isFalse);
      expect(favorites.getFolderComics(defaultFolder).single.name, 'First');
      expect(local.findByName('First'), isNotNull);
      expect(local.findByName('Second'), isNull);
      expect(favorites.existsFolder(folder), existing);
      expect(favorites.getFolderId(folder), originalId);
    });
  }
}
