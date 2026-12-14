import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/app_runtime/app_runtime.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/sync/sync.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_exit.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/js_engine.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';

import '../../widget_test_io.dart';

class _History extends HistoryManager {
  _History() : super.create();

  final firstWrite = Completer<void>();
  final secondWrite = Completer<void>();
  final historySaved = Completer<void>();
  final durations = <Duration>[];
  final events = <String>[];
  int flushes = 0;
  Object? flushFailure;

  @override
  Future<void> addReadDuration(History item, Duration duration) async {
    durations.add(duration);
    final number = durations.length;
    events.add('duration-$number-start');
    await (number == 1 ? firstWrite.future : secondWrite.future);
    events.add('duration-$number-end');
  }

  @override
  Future<void> flushReadingProgress({String? id, ComicType? type}) async {
    flushes++;
    events.add('flush');
    if (flushFailure case final failure?) throw failure;
    await historySaved.future;
  }

  void release() {
    if (!firstWrite.isCompleted) firstWrite.complete();
    if (!secondWrite.isCompleted) secondWrite.complete();
    if (!historySaved.isCompleted) historySaved.complete();
  }
}

class _PersistedHistory extends HistoryManager {
  _PersistedHistory() : super.create();

  int flushes = 0;

  @override
  Future<void> flushReadingProgress({String? id, ComicType? type}) async {
    flushes++;
    await super.flushReadingProgress(id: id, type: type);
  }
}

class _Favorites extends ChangeNotifier implements LocalFavoritesManager {
  @override
  void onRead(String id, ComicType type) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Reader extends Reader {
  _Reader({required super.key})
    : super(
        type: ComicType.local,
        cid: 'shutdown-book',
        name: 'Shutdown book',
        chapters: null,
        history: History.fromMap({
          'id': 'shutdown-book',
          'type': ComicType.local.value,
          'time': 1000,
          'title': 'Shutdown book',
          'ep': 1,
          'page': 1,
        }),
        author: '',
        tags: const [],
      );

  @override
  ReaderState createState() => _ReaderState();
}

class _ReaderState extends ReaderState {
  Duration elapsed = Duration.zero;
  late ReadingSessionTracker session;

  @override
  ReadingSessionTracker createReadingSessionTracker({
    Duration Function()? elapsedNow,
  }) => session = super.createReadingSessionTracker(elapsedNow: () => elapsed);

  @override
  void setImageCacheSize() {}

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _LateChapterSource extends Fake implements ComicSource {
  final pages = Completer<Res<List<String>>>();
  int requests = 0;

  @override
  String get key => 'late-chapter-source';
  @override
  String get name => 'Late chapter source';
  @override
  String get filePath => '';
  @override
  get updateReadProgressFunc => null;
  @override
  LoadComicPagesFunc get loadComicPages => (_, _) {
    requests++;
    return pages.future;
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late HistoryManager? previousHistory;
  late LocalFavoritesManager? previousFavorites;
  late Map<String, dynamic> previousSettings;
  late _History histories;

  setUp(() {
    previousHistory = HistoryManager.cache;
    previousFavorites = LocalFavoritesManager.cache;
    previousSettings =
        jsonDecode(jsonEncode(appdata.toJson()['settings']))
            as Map<String, dynamic>;
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
    appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
    appdata.settings['webdav'] = <String>[];
    appdata.settings['enableTurnPageByVolumeKey'] = false;
    appdata.implicitData['webdavAutoSync'] = false;
    appdata.implicitData['webdavSyncMode'] = 'manual';
    LocalFavoritesManager.cache = _Favorites();
    histories = _History();
    HistoryManager.cache = histories;
    DataSync.resetForTesting();
    DataSync.debugDisableWindowCloseHandler = true;
    Log.isMuted = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('window_manager'),
          (call) async => false,
        );
    configureAppExitPreparation(prepareReadingDataForExit);
  });

  tearDown(() async {
    histories.release();
    await ReadingSessionTracker.finishAll().catchError((Object _) {});
    ReadingSessionTracker.debugResetForTesting();
    configureAppExitPreparation(null);
    debugExitProcess = null;
    DataSync.resetForTesting();
    HistoryManager.cache = previousHistory;
    LocalFavoritesManager.cache = previousFavorites;
    previousSettings.forEach((key, value) => appdata.settings[key] = value);
    Log.clear();
    Log.isMuted = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('window_manager'), null);
  });

  testWidgets(
    'Reader pop then rapid close drains both session periods before history and exit',
    (tester) async {
      // setUp runs outside testWidgets' fakeAsync zone. Create the gates here
      // so completing a writer can be drained by tester.pump().
      histories = _History();
      HistoryManager.cache = histories;
      var exits = 0;
      final exited = Completer<int>();
      debugExitProcess = (code) {
        exits++;
        if (!exited.isCompleted) exited.complete(code);
      };
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (_, child) => WindowFrame(child!),
          home: const SizedBox.shrink(),
        ),
      );
      addTearDown(() async {
        histories.release();
        await tester.pumpWidget(const SizedBox.shrink());
      });
      final key = GlobalKey<_ReaderState>();
      unawaited(
        App.rootNavigatorKey.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => _Reader(key: key)),
        ),
      );
      await tester.pumpAndSettle();
      final reader = key.currentState!;
      reader.onReaderContentReady();
      reader.elapsed = const Duration(seconds: 10);
      final checkpoint = reader.session.checkpoint();
      await tester.pump();
      expect(histories.durations, const [Duration(seconds: 10)]);
      reader.elapsed = const Duration(seconds: 15);
      expect(reader.session.isRunning, isTrue);

      await tester.tap(find.byType(WindowButton).last);
      await tester.pumpAndSettle();
      expect(key.currentState, isNull);
      expect(reader.session.isRunning, isFalse);
      expect(exits, 0);
      expect(histories.flushes, 0);
      await tester.tap(find.byType(WindowButton).last);
      await tester.tap(find.byType(WindowButton).last);
      expect(exits, 0);
      expect(histories.durations, const [Duration(seconds: 10)]);
      expect(histories.flushes, 0);
      histories.firstWrite.complete();
      await tester.pump();
      expect(histories.durations, const [
        Duration(seconds: 10),
        Duration(seconds: 5),
      ]);
      expect(histories.flushes, 0);
      expect(exits, 0);
      histories.secondWrite.complete();
      await tester.pump();
      expect(histories.events.take(4), [
        'duration-1-start',
        'duration-1-end',
        'duration-2-start',
        'duration-2-end',
      ]);
      expect(histories.flushes, greaterThan(0));
      expect(exits, 0);
      histories.historySaved.complete();
      await runWidgetIo(tester, () async {
        await checkpoint;
        await exited.future;
      });
      await tester.pump();
      expect(await exited.future, 0);
      expect(exits, 1);
      expect(tester.takeException(), isNull);
    },
  );

  for (final javascript in [true, false]) {
    testWidgets('迟到的${javascript ? '脚本' : 'Dart'}错误不影响返回、关窗和当前阅读进度落盘', (
      tester,
    ) async {
      final directory = Directory.systemTemp.createTempSync('late-reader-');
      App.dataPath = App.cachePath = directory.path;
      final comics = Directory('${directory.path}/comics')..createSync();
      File('${directory.path}/local_path').writeAsStringSync(comics.path);
      LocalManager.resetForTesting();
      LocalManager.debugSkipComicSourceInit = true;
      final source = _LateChapterSource();
      ComicSourceManager().add(source);
      final manager = _PersistedHistory();
      HistoryManager.cache = manager;
      final type = ComicType.fromKey(source.key);
      final item = History.fromMap({
        'id': 'late-chapter',
        'type': type.value,
        'time': 1000,
        'title': '迟到的图集',
        'ep': 1,
        'page': 2,
      });
      final messenger = tester.binding.defaultBinaryMessenger;
      final memoryChannel = const MethodChannel('flutter_memory_info');
      messenger.setMockMethodCallHandler(memoryChannel, (_) async => 1 << 30);
      addTearDown(() async {
        if (!source.pages.isCompleted) {
          source.pages.complete(const Res(<String>[]));
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 250));
        await runWidgetIo(tester, manager.waitForAsyncWrites);
        manager.close();
        ComicSourceManager().remove(source.key);
        LocalManager.resetForTesting();
        messenger.setMockMethodCallHandler(memoryChannel, null);
        directory.deleteSync(recursive: true);
      });
      await runWidgetIo(tester, () async {
        await manager.init();
        await LocalManager().init();
        manager.addHistory(item);
      });
      var exits = 0;
      final exited = Completer<int>();
      debugExitProcess = (code) {
        exits++;
        if (!exited.isCompleted) exited.complete(code);
      };
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (_, child) => WindowFrame(child!),
          home: const SizedBox.shrink(),
        ),
      );
      final navigator = App.rootNavigatorKey.currentState!;
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(
            builder: (_) => Reader(
              type: type,
              cid: item.id,
              name: item.title,
              chapters: null,
              history: item,
              author: '',
              tags: const [],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(source.requests, 1);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      manager.recordReadingProgress(
        item,
        position: const ReadingPosition(ep: 1, page: 9),
        source: ReadingNavigationSource.automatic,
      );

      if (javascript) {
        // 返回转场期间漫画源才报告脚本错误。
        navigator.pop();
        source.pages.complete(
          Res.error(JavaScriptRuntimeException('迟到的脚本错误').toString()),
        );
        await tester.pump();
      } else {
        // 第一次关窗只退出阅读器，源请求继续挂起。
        await tester.tap(find.byType(WindowButton).last);
      }
      await tester.pumpAndSettle();
      expect(find.byType(Reader, skipOffstage: false), findsNothing);
      expect(exited.isCompleted, isFalse);

      await tester.tap(find.byType(WindowButton).last);
      if (!javascript) {
        expect(source.pages.isCompleted, isFalse);
        source.pages.completeError(StateError('阅读器销毁后的源错误'));
      }
      await runWidgetIo(tester, () async {
        await exited.future;
      });
      await tester.pump();

      expect(await exited.future, 0);
      expect(exits, 1);
      expect(manager.flushes, greaterThan(0));
      int? savedPage;
      await runWidgetIo(tester, () async {
        final reopened = HistoryManager.create();
        await reopened.init();
        try {
          savedPage = reopened.find(item.id, type)?.resumePosition?.page;
        } finally {
          reopened.close();
        }
      });
      expect(savedPage, 9);
      expect(tester.takeException(), isNull);
    });
  }

  test(
    'runtime exit persists both queued duration periods and the final page',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'reader-exit-history-',
      );
      App.dataPath = directory.path;
      App.cachePath = directory.path;
      final manager = _PersistedHistory();
      HistoryManager.cache = manager;
      final firstStarted = Completer<void>();
      final secondStarted = Completer<void>();
      final firstWrite = Completer<void>();
      final secondWrite = Completer<void>();
      final durations = <Duration>[];
      Future<void>? closing;
      addTearDown(() async {
        if (!firstWrite.isCompleted) firstWrite.complete();
        if (!secondWrite.isCompleted) secondWrite.complete();
        if (closing != null) await closing;
        await ReadingSessionTracker.finishAll();
        await manager.flushReadingProgress();
        manager.close();
        await directory.delete(recursive: true);
      });
      await manager.init();
      final item = History.fromMap({
        'id': 'persisted-exit',
        'type': ComicType.local.value,
        'time': 1000,
        'title': 'Persisted exit',
        'ep': 1,
        'page': 2,
      });
      manager.addHistory(item);
      var elapsed = Duration.zero;
      final tracker = ReadingSessionTracker(
        elapsedNow: () => elapsed,
        checkpointInterval: const Duration(days: 1),
        onDuration: (duration) async {
          durations.add(duration);
          if (durations.length == 1) {
            firstStarted.complete();
            await firstWrite.future;
          } else {
            secondStarted.complete();
            await secondWrite.future;
          }
          await manager.addReadDuration(item, duration);
        },
      );
      var exits = 0;
      debugExitProcess = (_) => exits++;
      tracker.start();
      elapsed = const Duration(seconds: 10);
      final checkpoint = tracker.checkpoint();
      await firstStarted.future;
      elapsed = const Duration(seconds: 15);
      final disposing = tracker.dispose();
      manager.recordReadingProgress(
        item,
        position: const ReadingPosition(ep: 1, page: 9),
        source: ReadingNavigationSource.automatic,
      );
      final shutdown = exitApp();
      closing = shutdown;
      expect(manager.flushes, 0);
      expect(exits, 0);
      firstWrite.complete();
      await secondStarted.future;
      expect(durations, const [Duration(seconds: 10), Duration(seconds: 5)]);
      expect(exits, 0);
      secondWrite.complete();
      await Future.wait([checkpoint, disposing, shutdown]);
      expect(exits, 1);
      expect(manager.flushes, greaterThan(0));
      final saved = manager.getAll().single;
      expect(saved.readDurationMs, 15000);
      expect(saved.resumePosition?.page, 9);
    },
  );

  test(
    'runtime preparation refuses a failed duration without retrying it',
    () async {
      var elapsed = Duration.zero;
      var writes = 0;
      var exits = 0;
      final failure = StateError('duration failed');
      final tracker = ReadingSessionTracker(
        elapsedNow: () => elapsed,
        checkpointInterval: const Duration(days: 1),
        onDuration: (_) async {
          writes++;
          throw failure;
        },
      );
      debugExitProcess = (_) => exits++;
      tracker.start();
      elapsed = const Duration(seconds: 10);
      await tracker.checkpoint();
      await expectLater(exitApp(), throwsA(same(failure)));
      await expectLater(exitApp(), throwsA(same(failure)));
      expect(writes, 1);
      expect(histories.flushes, 0);
      expect(exits, 0);
    },
  );

  test(
    'runtime preparation propagates history failure and releases exit for another request',
    () async {
      var exits = 0;
      debugExitProcess = (_) => exits++;
      final failure = StateError('history failed');
      histories.flushFailure = failure;
      await expectLater(exitApp(), throwsA(same(failure)));
      expect(exits, 0);
      histories.flushFailure = null;
      histories.historySaved.complete();
      await exitApp();
      expect(histories.flushes, 2);
      expect(exits, 1);
    },
  );
}
