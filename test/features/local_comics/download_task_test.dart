import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart' as archive;
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/app_runtime/android_downloads.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/import_export/import_export.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/network/images.dart';

import '../../support/sqlite.dart';
import '../../widget_test_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const sourceKey = 'download_task_test_source';

  setUp(() {
    ComicSourceManager().remove(sourceKey);
    ComicSourceManager().add(_testSource(sourceKey));
    appdata.settings['downloadThreads'] = 1;
    appdata.settings['skipUnavailableDownloadImages'] = false;
  });

  tearDown(() {
    ImageDownloader.debugLoadComicImageUnwrapped = null;
    ComicSourceManager().remove(sourceKey);
    LocalManager().downloadingTasks.clear();
    LocalManager.resetForTesting();
  });

  test('the skip default applies only to new tasks', () {
    appdata.settings['skipUnavailableDownloadImages'] = true;
    final task = ImagesDownloadTask(
      source: ComicSource.find(sourceKey)!,
      comicId: 'defaults',
    );
    expect(task.skipUnavailableImages, isTrue);
    final oldSnapshot = task.toJson()..remove('skipUnavailableImages');
    expect(
      ImagesDownloadTask.fromJson(oldSnapshot)!.skipUnavailableImages,
      isFalse,
    );
    expect(
      ImagesDownloadTask(
        source: task.source,
        comicId: 'override',
        skipUnavailableImages: false,
      ).skipUnavailableImages,
      isFalse,
    );
  });

  test('ImagesDownloadTask pause cancels active image stream', () async {
    final dataDir = Directory.systemTemp.createTempSync(
      'venera-download-data-',
    );
    final cacheDir = Directory.systemTemp.createTempSync(
      'venera-download-cache-',
    );
    final downloadDir = Directory.systemTemp.createTempSync(
      'venera-download-task-',
    );
    addTearDown(() {
      if (dataDir.existsSync()) {
        dataDir.deleteSync(recursive: true);
      }
      if (cacheDir.existsSync()) {
        cacheDir.deleteSync(recursive: true);
      }
      if (downloadDir.existsSync()) {
        downloadDir.deleteSync(recursive: true);
      }
    });

    App.dataPath = dataDir.path;
    App.cachePath = cacheDir.path;

    final streamStarted = Completer<void>();
    final streamCanceled = Completer<void>();
    final controller = StreamController<ImageDownloadProgress>(
      onListen: () {
        if (!streamStarted.isCompleted) {
          streamStarted.complete();
        }
      },
      onCancel: () {
        if (!streamCanceled.isCompleted) {
          streamCanceled.complete();
        }
      },
    );
    addTearDown(() async {
      if (!controller.isClosed) {
        await controller.close();
      }
    });

    ImageDownloader.debugLoadComicImageUnwrapped =
        (imageKey, sourceKey, cid, eid, {target}) {
          return controller.stream;
        };

    final task = ImagesDownloadTask.fromJson({
      'type': 'ImagesDownloadTask',
      'source': sourceKey,
      'comicId': 'comic-1',
      'comic': {
        'title': 'Test Comic',
        'subtitle': '',
        'cover': 'cover.jpg',
        'description': '',
        'tags': <String, List<String>>{},
        'chapters': null,
        'sourceKey': sourceKey,
        'comicId': 'comic-1',
      },
      'chapters': null,
      'path': downloadDir.path,
      'cover': 'cover.jpg',
      'images': {
        '': ['image-1'],
      },
      'downloadedCount': 0,
      'totalCount': 1,
      'index': 0,
      'chapter': 0,
    })!;

    task.resume();
    await streamStarted.future.timeout(const Duration(seconds: 1));
    controller.add(
      const ImageDownloadProgress(currentBytes: 8, totalBytes: 16),
    );
    await pumpEventQueue();

    task.pause();

    await streamCanceled.future.timeout(const Duration(seconds: 1));
    await task.debugResumeFuture!.timeout(const Duration(seconds: 1));

    expect(task.isPaused, isTrue);
    expect(task.isError, isFalse);
  });

  test('ImagesDownloadTask pause wakes retry delay', () async {
    final source = _testSource(
      sourceKey,
      loadComicInfo: (id) async {
        throw 'network unavailable';
      },
    );
    ComicSourceManager().remove(sourceKey);
    ComicSourceManager().add(source);

    final task = ImagesDownloadTask(source: source, comicId: 'comic-1');

    task.resume();
    await pumpEventQueue();

    task.pause();

    await task.debugResumeFuture!.timeout(const Duration(milliseconds: 500));
    expect(task.isPaused, isTrue);
    expect(task.isError, isFalse);
  });

  test('ImagesDownloadTask rejects unsupported image data', () async {
    final dataDir = Directory.systemTemp.createTempSync(
      'venera-download-data-',
    );
    final cacheDir = Directory.systemTemp.createTempSync(
      'venera-download-cache-',
    );
    final downloadDir = Directory.systemTemp.createTempSync(
      'venera-download-task-',
    );
    addTearDown(() {
      if (dataDir.existsSync()) {
        dataDir.deleteSync(recursive: true);
      }
      if (cacheDir.existsSync()) {
        cacheDir.deleteSync(recursive: true);
      }
      if (downloadDir.existsSync()) {
        downloadDir.deleteSync(recursive: true);
      }
    });

    App.dataPath = dataDir.path;
    App.cachePath = cacheDir.path;
    ImageDownloader.debugLoadComicImageUnwrapped =
        (imageKey, sourceKey, cid, eid, {target}) => Stream.value(
          ImageDownloadProgress(
            currentBytes: 1,
            totalBytes: 1,
            imageBytes: Uint8List.fromList([1]),
          ),
        );

    final task = ImagesDownloadTask.fromJson({
      'type': 'ImagesDownloadTask',
      'source': sourceKey,
      'comicId': 'comic-1',
      'comic': {
        'title': 'Test Comic',
        'subtitle': '',
        'cover': 'cover.jpg',
        'description': '',
        'tags': <String, List<String>>{},
        'chapters': null,
        'sourceKey': sourceKey,
        'comicId': 'comic-1',
      },
      'chapters': null,
      'path': downloadDir.path,
      'cover': 'cover.jpg',
      'images': {
        '': ['image-1'],
      },
      'downloadedCount': 0,
      'totalCount': 1,
      'index': 0,
      'chapter': 0,
    })!;

    task.resume();
    await task.debugResumeFuture!.timeout(const Duration(seconds: 1));

    expect(task.isError, isTrue);
    expect(task.message, contains('Unsupported image data'));
    expect(
      File('${downloadDir.path}${Platform.pathSeparator}0.').existsSync(),
      isFalse,
    );
  });

  test(
    'missing pages survive restart and repair keeps successful files',
    () async {
      final root = Directory.systemTemp.createTempSync('download-missing-');
      final output = Directory('${root.path}/book')..createSync();
      App.dataPath = App.cachePath = root.path;
      File('${root.path}/local_path').writeAsStringSync(root.path);
      final manager = LocalManager();
      final skipInit = LocalManager.debugSkipComicSourceInit;
      LocalManager.debugSkipComicSourceInit = true;
      try {
        await manager.init();
      } finally {
        LocalManager.debugSkipComicSourceInit = skipInit;
      }
      addTearDown(() async {
        await manager.pendingDownloadTaskWrites;
        LocalManager.resetForTesting();
        await root.delete(recursive: true);
      });
      final requests = <String, int>{};
      var repair = false;
      final imageStarted = Completer<void>(), releaseImage = Completer<void>();
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==',
      );
      File('${output.path}/cover.png').writeAsBytesSync(png);
      ImageDownloader.debugLoadComicImageUnwrapped =
          (image, source, cid, eid, {target}) async* {
            requests.update(image, (count) => count + 1, ifAbsent: () => 1);
            if (image == 'missing' && !repair) {
              if (!imageStarted.isCompleted) imageStarted.complete();
              await releaseImage.future;
              final request = RequestOptions(
                path: 'https://example.invalid/image',
              );
              throw DioException(
                requestOptions: request,
                type: DioExceptionType.badResponse,
                response: Response(requestOptions: request, statusCode: 404),
              );
            }
            yield ImageDownloadProgress(
              currentBytes: png.length,
              totalBytes: png.length,
              imageBytes: png,
            );
          };
      final details = {
        'title': 'Test Comic',
        'subtitle': '',
        'cover': 'cover.png',
        'description': '',
        'tags': <String, List<String>>{},
        'chapters': null,
        'sourceKey': sourceKey,
        'comicId': 'comic-1',
      };
      ComicSourceManager().remove(sourceKey);
      ComicSourceManager().add(
        _testSource(
          sourceKey,
          loadComicInfo: (_) async => Res(ComicDetails.fromJson(details)),
          loadComicPages: (_, _) async => const Res(['missing', 'available']),
        ),
      );
      final task = ImagesDownloadTask.fromJson({
        'type': 'ImagesDownloadTask',
        'source': sourceKey,
        'comicId': 'comic-1',
        'comic': details,
        'path': output.path,
        'cover': 'file://${output.path}/cover.png',
        'images': {
          '': ['missing', 'available'],
        },
        'downloadedCount': 0,
        'totalCount': 2,
        'index': 0,
        'chapter': 0,
        'skipUnavailableImages': true,
      })!;
      final queued = _QueuedTask();
      manager.downloadingTasks.addAll([task, queued]);
      const channel = MethodChannel('venera/downloads');
      final serviceCalls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        serviceCalls.add(call.method);
        return call.method == 'start' ? true : null;
      });
      final service = AndroidDownloads(manager: manager, channel: channel)
        ..start();
      addTearDown(() async {
        await service.close();
        messenger.setMockMethodCallHandler(channel, null);
      });
      task.resume();
      await imageStarted.future;
      await pumpEventQueue();
      expect(serviceCalls.where((method) => method == 'start'), hasLength(1));
      service.didChangeAppLifecycleState(AppLifecycleState.paused);
      releaseImage.complete();
      await task.debugResumeFuture!;
      await pumpEventQueue();
      expect(serviceCalls.where((method) => method == 'start'), hasLength(1));
      expect(serviceCalls.where((method) => method == 'stop'), isEmpty);
      expect(task.isError, isFalse);
      expect(task.isAwaitingMissingPages, isTrue);
      expect(queued.resumes, 1);
      queued.pause();
      expect(task.missingImageCount, 1);
      expect(task.progress, 0.5);
      expect(manager.find(task.id, task.comicType)!.isIncomplete, isTrue);
      final pages = await manager.getImages(task.id, task.comicType, 1);
      expect(pages, hasLength(2));
      expect(pages.first, startsWith('missing-download://'));
      expect(pages.last, endsWith('1.png'));
      expect(File('${output.path}/1.png').existsSync(), isTrue);
      final saved =
          jsonDecode(
                File('${root.path}/downloading_tasks.json').readAsStringSync(),
              )
              as List;
      final restored =
          DownloadTask.fromJson(Map<String, dynamic>.from(saved.first))!
              as ImagesDownloadTask;
      expect(restored.isPaused, isTrue);
      expect(restored.missingImageCount, 1);
      expect(restored.skipUnavailableImages, isTrue);
      expect(restored.isAwaitingMissingPages, isTrue);
      manager.downloadingTasks
        ..clear()
        ..add(restored);
      repair = true;
      restored.resume();
      await restored.debugResumeFuture!;
      await manager.pendingDownloadTaskWrites;
      expect(restored.missingImageCount, 0);
      expect(restored.progress, 1);
      expect(requests, {'missing': 2, 'available': 1});
      expect(manager.find(restored.id, restored.comicType), isNotNull);
      expect(manager.downloadingTasks, isEmpty);
      expect(File('${output.path}/0.png').existsSync(), isTrue);
    },
  );

  test('ImagesDownloadTask cancel before path stops speed recorder', () async {
    final dataDir = Directory.systemTemp.createTempSync(
      'venera-download-data-',
    );
    final cacheDir = Directory.systemTemp.createTempSync(
      'venera-download-cache-',
    );
    addTearDown(() async {
      await pumpEventQueue();
      if (dataDir.existsSync()) {
        await dataDir.delete(recursive: true);
      }
      if (cacheDir.existsSync()) {
        await cacheDir.delete(recursive: true);
      }
    });

    App.dataPath = dataDir.path;
    App.cachePath = cacheDir.path;

    final source = ComicSource.find(sourceKey)!;
    final task = ImagesDownloadTask(source: source, comicId: 'comic-1');
    LocalManager().downloadingTasks.add(task);

    task.runRecorder();
    expect(task.timer, isNotNull);

    task.cancel();
    await pumpEventQueue();

    expect(task.timer, isNull);
    expect(LocalManager().downloadingTasks, isNot(contains(task)));
  });

  group(
    '图片下载恢复',
    () {
      late Directory root;
      late LocalManager manager;
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==',
      );
      final imageData = ImageDownloadProgress(
        currentBytes: png.length,
        totalBytes: png.length,
        imageBytes: png,
      );

      setUp(() async {
        root = Directory.systemTemp.createTempSync('venera-download-recovery-');
        App.dataPath = App.cachePath = root.path;
        File('${root.path}/local_path').writeAsStringSync(root.path);
        manager = LocalManager();
        addTearDown(() async {
          await manager.pendingDownloadTaskWrites;
          LocalManager.resetForTesting();
          await root.delete(recursive: true);
        });
        final skipInit = LocalManager.debugSkipComicSourceInit;
        LocalManager.debugSkipComicSourceInit = true;
        try {
          await manager.init();
        } finally {
          LocalManager.debugSkipComicSourceInit = skipInit;
        }
      });

      ComicDetails details(
        String id, {
        int chapterCount = 0,
        Map<String, String>? catalog,
      }) => ComicDetails.fromJson({
        'title': id,
        'cover': 'cover.png',
        'tags': <String, List<String>>{},
        'sourceKey': sourceKey,
        'comicId': id,
        if (catalog != null)
          'chapters': catalog
        else if (chapterCount > 0)
          'chapters': {
            for (var i = 1; i <= chapterCount; i++) 'ch$i': 'Chapter $i',
          },
      });

      void configureImages(LoadComicPagesFunc load, {LoadComicFunc? info}) {
        ComicSourceManager().remove(sourceKey);
        ComicSourceManager().add(
          _testSource(sourceKey, loadComicPages: load, loadComicInfo: info),
        );
        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, _) => {
            'loadBytes': (CancelToken _) async => png,
          },
        );
        addTearDown(ImageDownloader.debugResetSourceImageLoading);
        addTearDown(CacheManager.resetForTesting);
        ImageDownloader.debugLoadComicImageUnwrapped = (_, _, _, _, {target}) =>
            Stream.value(imageData);
      }

      ImagesDownloadTask imageTask(String id, {int chapterCount = 0}) =>
          ImagesDownloadTask(
            source: ComicSource.find(sourceKey)!,
            comicId: id,
            comic: details(id, chapterCount: chapterCount),
          );

      Future<LocalComic> seedIncompleteBook(
        String id,
        Map<String, String> catalog,
        Map<String, IncompleteChapter> missing,
      ) async {
        final directory = Directory('${root.path}/$id')..createSync();
        File('${directory.path}/cover.png').writeAsBytesSync(png);
        for (final chapter in missing.keys) {
          final folder = LocalManager.getChapterDirectoryName(chapter);
          Directory('${directory.path}/$folder').createSync();
          File('${directory.path}/$folder/0.png').writeAsBytesSync(png);
        }
        final local = LocalComic(
          id: id,
          title: id,
          subtitle: '',
          tags: const [],
          directory: id,
          chapters: ComicChapters(catalog),
          cover: 'cover.png',
          comicType: ComicType.fromKey(sourceKey),
          downloadedChapters: const [],
          incompleteChapters: missing,
          createdAt: DateTime(2026),
        );
        await manager.add(local);
        return local;
      }

      Future<void> restartQueue() async {
        await manager.pendingDownloadTaskWrites;
        LocalManager.resetForTesting();
        LocalManager.debugSkipComicSourceInit = true;
        manager = LocalManager();
        await manager.init();
      }

      test(
        'pause immediately cancels a cover awaiting its first byte',
        () async {
          final started = Completer<CancelToken>();
          final pending = Completer<Uint8List>();
          addTearDown(ImageDownloader.debugResetSourceImageLoading);
          addTearDown(CacheManager.resetForTesting);
          ImageDownloader.configureSourceImageLoading(
            thumbnailLoadingConfig: (_, _) => {
              'loadBytes': (CancelToken token) {
                started.complete(token);
                return pending.future;
              },
            },
          );
          final task = imageTask('cover-pause');
          manager.addTask(task);
          final token = await started.future.timeout(_queueDeadline);
          task.pause();
          await token.whenCancel.timeout(const Duration(seconds: 1));
          await task.debugResumeFuture!.timeout(const Duration(seconds: 1));
          expect(task.isPaused, isTrue);
          pending.complete(png);
          await pumpEventQueue();
          expect(task.cover, 'cover.png');
        },
      );

      test('cover failure logs only a stable category', () async {
        addTearDown(ImageDownloader.debugResetSourceImageLoading);
        addTearDown(CacheManager.resetForTesting);
        const url =
            'https://example.invalid/signed-private-path?custom=secret-token';
        var attempts = 0;
        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, _) => {
            'loadBytes': (CancelToken token) async {
              attempts++;
              throw CloudflareException(url);
            },
          },
        );
        final muted = Log.isMuted;
        Log.isMuted = false;
        addTearDown(() => Log.isMuted = muted);
        Log.clear();
        final task = imageTask('cover-blocked');
        manager.addTask(task);
        await task.debugResumeFuture!.timeout(_queueDeadline);
        expect(attempts, 1);
        final logs = Log.logs
            .where((item) => item.title == 'Download cover')
            .single;
        expect(logs.content, 'cloudflare (HTTP 403)');
        expect(Log.logs.join(), isNot(contains('signed-private-path')));
        expect(Log.logs.join(), isNot(contains('secret-token')));
        expect(task.message, isNot(contains(url)));
      });

      testWidgets('下载目录重导入保留分组、章名和页序，缺失或损坏索引时按目录读取', (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.rootNavigatorKey,
            home: const Scaffold(),
          ),
        );
        await runWidgetIo(tester, () async {
          const id = 'grouped-download';
          configureImages(
            (_, chapter) async =>
                Res(chapter == 'z:1' ? ['first', 'second'] : ['last']),
          );
          final task = ImagesDownloadTask(
            source: ComicSource.find(sourceKey)!,
            comicId: id,
            comic: ComicDetails.fromJson({
              'title': id,
              'cover': 'cover.png',
              'tags': <String, List<String>>{},
              'sourceKey': sourceKey,
              'comicId': id,
              'chapters': {
                '正篇': {'z:1': '第一话'},
                '番外': {'a': '后记'},
              },
            }),
          );
          manager.addTask(task);
          await task.pendingCleanup.timeout(_queueDeadline);
          final downloaded = manager.find(id, task.comicType)!;
          final index = File('${downloaded.baseDir}/venera_chapters.json');
          final original = await index.readAsString();
          await index.delete();
          expect(
            await LocalComicMetadata.rebuildDownloadedChapters(
              downloaded,
              isCancelled: () => true,
            ),
            ChapterIndexResult.cancelled,
          );
          expect(index.existsSync(), isFalse);
          expect(
            await LocalComicMetadata.rebuildDownloadedChapters(downloaded),
            ChapterIndexResult.created,
          );
          expect(await index.readAsString(), original);
          manager.removeComic(downloaded);
          expect(await const ImportComic().localDownloads(), isTrue);
          final book = manager.getComics(LocalSortType.name).single;
          expect(book.chapters!.groups, ['正篇', '番外']);
          expect(book.chapters!.getGroup('正篇'), {'z_1': '第一话'});
          expect(book.chapters!.getGroup('番外'), {'a': '后记'});
          expect(book.downloadedChapters, ['z_1', 'a']);
          final pages = await manager.getImages(book.id, book.comicType, 1);
          expect(pages.map((page) => page.replaceAll('\\', '/')), [
            endsWith('/z_1/0.png'),
            endsWith('/z_1/1.png'),
          ]);
          final last = await manager.getImages(book.id, book.comicType, 2);
          expect(last.single.replaceAll('\\', '/'), endsWith('/a/0.png'));
          manager.removeComic(book);
          for (final damaged in [true, false]) {
            if (damaged) {
              await index.writeAsString('{');
            } else {
              await index.delete();
            }
            expect(await const ImportComic().localDownloads(), isTrue);
            final fallback = manager.getComics(LocalSortType.name).single;
            expect(fallback.chapters!.allChapters, {'a': 'a', 'z_1': 'z_1'});
            manager.removeComic(fallback);
          }
        });
        await tester.pumpAndSettle();
      });

      test('补建章节索引保留源顺序和缺页，重复执行不覆盖已有文件', () async {
        final book = await seedIncompleteBook(
          'old-download',
          {'z:1': '第一话', 'a': '后记'},
          {
            'z:1': IncompleteChapter(pageCount: 3, missing: [1, 2]),
            'a': IncompleteChapter(pageCount: 2, missing: [1]),
          },
        );
        final index = File('${book.baseDir}/venera_chapters.json');
        final before = await manager.getImages(book.id, book.comicType, 'z:1');
        expect(index.existsSync(), isFalse);
        final results = await Future.wait([
          for (var i = 0; i < 2; i++)
            LocalComicMetadata.rebuildDownloadedChapters(book),
        ]);
        expect(
          results,
          unorderedEquals([
            ChapterIndexResult.created,
            ChapterIndexResult.existing,
          ]),
        );
        final data = jsonDecode(await index.readAsString()) as Map;
        expect(data['format'], 'venera-plus-chapters-1');
        final rows = (data['chapters'] as List).cast<Map>();
        expect(rows.map((row) => row['title']), ['第一话', '后记']);
        expect(rows.map((row) => row['directory']), ['z_1', 'a']);
        expect(
          rows.first['incomplete'],
          book.incompleteChapters['z:1']!.toJson(),
        );
        const custom = '{"format":"custom","chapters":[]}';
        await index.writeAsString(custom);
        expect(
          await LocalComicMetadata.rebuildDownloadedChapters(book),
          ChapterIndexResult.unknown,
        );
        expect(await index.readAsString(), custom);
        expect(await manager.getImages(book.id, book.comicType, 'z:1'), before);
        await index.delete();
        await Directory('${book.baseDir}/a').rename('${book.baseDir}/moved');
        expect(
          await LocalComicMetadata.rebuildDownloadedChapters(book),
          ChapterIndexResult.missing,
        );
        expect(index.existsSync(), isFalse);
      });

      test('分项补页只请求选中章节和页，失败、重启与全部补齐保留未选记录', () async {
        const id = 'targeted-repair';
        const catalog = {'ch1': 'One', 'ch2': 'Two'};
        final lists = <String?>[];
        final requested = <String>[];
        final available = <String>{};
        configureImages((_, chapter) async {
          lists.add(chapter);
          return Res(['$chapter-0', '$chapter-1', '$chapter-2']);
        }, info: (_) async => Res(details(id, catalog: catalog)));
        ImageDownloader
            .debugLoadComicImageUnwrapped = (image, _, _, _, {target}) {
          requested.add(image);
          return image.endsWith('-0') || available.contains(image)
              ? Stream.value(imageData)
              : _missingImage('https://example.invalid/?token=not-for-storage');
        };
        final task = imageTask(id, chapterCount: 2)
          ..skipUnavailableImages = true;
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isAwaitingMissingPages, isTrue);
        expect(
          task.failureDetails.keys,
          unorderedEquals([('ch1', 1), ('ch1', 2), ('ch2', 1), ('ch2', 2)]),
        );
        expect(jsonEncode(task.toJson()), isNot(contains('not-for-storage')));
        final good = File('${task.path}/ch1/0.png');
        final original = good.readAsBytesSync();
        lists.clear();
        requested.clear();
        await task.retryFailures(chapter: 'ch1', page: 1);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(lists, ['ch1']);
        expect(requested, ['ch1-1']);
        expect(task.failureDetails, hasLength(4));
        expect(manager.find(id, task.comicType)!.missingImageCount, 4);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.failureDetails, task.failureDetails);
        expect(restored.isAwaitingMissingPages, isTrue);
        available.addAll(['ch1-1', 'ch1-2', 'ch2-1', 'ch2-2']);
        requested.clear();
        await restored.retryFailures(chapter: 'ch1', page: 2);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requested, ['ch1-2']);
        expect(restored.missingImageCount, 3);
        expect(
          manager.find(id, task.comicType)!.incompleteChapters['ch1']!.missing,
          [1],
        );
        await restored.retryFailures(chapter: 'ch2');
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(lists, ['ch1', 'ch1', 'ch2']);
        expect(requested, ['ch1-2', 'ch2-1', 'ch2-2']);
        expect(restored.failureDetails.keys, [('ch1', 1)]);
        final partial = manager.find(id, task.comicType)!;
        expect(partial.downloadedChapters, ['ch2']);
        expect(partial.incompleteChapters['ch1']!.missing, [1]);
        await restored.retryFailures();
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requested, ['ch1-2', 'ch2-1', 'ch2-2', 'ch1-1']);
        expect(good.readAsBytesSync(), original);
        expect(manager.downloadingTasks, isEmpty);
        expect(manager.find(id, task.comicType)!.isIncomplete, isFalse);
      });

      for (final published in [false, true]) {
        test('首次转待补写库${published ? '后' : '前'}中断，恢复只交接，不请求未选页', () async {
          const id = 'first-selective-publication';
          final lists = <String?>[];
          final requests = <String>[];
          configureImages((_, chapter) async {
            lists.add(chapter);
            return const Res(['good', 'missing', 'denied']);
          }, info: (_) async => Res(details(id)));
          var allowThird = false;
          var allowSecond = false;
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                requests.add(image);
                if (image == 'missing' && !allowSecond) {
                  return _missingImage(image);
                }
                if (image == 'denied' && !allowThird) {
                  return _missingImage(image, statusCode: 403);
                }
                return Stream.value(imageData);
              };
          final task = imageTask(id)..skipUnavailableImages = true;
          manager.addTask(task);
          await task.pendingCleanup.timeout(_queueDeadline);
          expect(task.isError, isTrue);
          expect(task.failureDetails.keys, unorderedEquals([('', 1), ('', 2)]));
          expect(manager.find(id, task.comicType), isNull);
          allowThird = true;
          final failedWrite = _FailRepairQueueWrite(
            shouldFail: (contents) => (jsonDecode(contents) as List).any(
              (entry) => entry['awaitingMissingPages'] == true,
            ),
          );
          await IOOverrides.runWithIOOverrides(() async {
            await task.retryFailures(chapter: '', page: 2);
            await task.pendingCleanup.timeout(_queueDeadline);
            await manager.pendingDownloadTaskWrites;
          }, failedWrite);
          final checkpoint = failedWrite.previousSnapshot!;
          final snapshot = (jsonDecode(checkpoint) as List).single as Map;
          expect(snapshot['retryTargets'], [
            ['', 2],
          ]);
          expect(task.isError, isTrue);
          final saved = manager.find(id, task.comicType)!;
          expect(saved.incompleteChapters['']!.missing, [1]);
          if (!published) manager.remove(id, task.comicType);
          File(
            '${root.path}/downloading_tasks.json',
          ).writeAsStringSync(checkpoint);
          await restartQueue();
          final restored =
              manager.downloadingTasks.single as ImagesDownloadTask;
          final next = _QueuedTask();
          manager.addTask(next);
          await restored.pendingCleanup.timeout(_queueDeadline);
          await manager.pendingDownloadTaskWrites;
          expect(next.resumes, 1);
          expect(restored.isAwaitingMissingPages, isTrue);
          expect(restored.toJson().containsKey('retryTargets'), isFalse);
          expect(restored.failureDetails.keys, [('', 1)]);
          expect(lists, [null]);
          expect(requests, ['good', 'missing', 'denied', 'denied']);
          final current = manager.find(id, task.comicType)!;
          expect(current.incompleteChapters['']!.missing, [1]);
          if (published) expect(current.createdAt, saved.createdAt);
          next.pause();
          manager.removeTask(next);
          allowSecond = true;
          await restored.retryFailures(chapter: '', page: 1);
          await restored.pendingCleanup.timeout(_queueDeadline);
          expect(requests, ['good', 'missing', 'denied', 'denied', 'missing']);
          expect(manager.find(id, task.comicType)!.isIncomplete, isFalse);
          expect(manager.downloadingTasks, isEmpty);
        });
      }

      for (final (published, alone) in [
        (false, false),
        (true, false),
        (false, true),
      ]) {
        test(
          '定向补页写库${published ? '后' : '前'}中断，${alone ? '单任务恢复通知书库' : '自动恢复只发布并交接'}，未选章保持待补',
          () async {
            const id = 'selective-publication';
            const catalog = {'ch1': 'One', 'ch2': 'Two'};
            final incomplete = IncompleteChapter(pageCount: 2, missing: [1]);
            final local = await seedIncompleteBook(id, catalog, {
              'ch1': incomplete,
              'ch2': incomplete,
            });
            final lists = <String?>[];
            final images = <String>[];
            configureImages((_, chapter) async {
              lists.add(chapter);
              return Res(['$chapter-0', '$chapter-1']);
            }, info: (_) async => Res(details(id, catalog: catalog)));
            ImageDownloader.debugLoadComicImageUnwrapped =
                (image, _, _, _, {target}) {
                  images.add(image);
                  return Stream.value(imageData);
                };
            final task = ImagesDownloadTask.fromJson(
              imageTask(id, chapterCount: 2).toJson()
                ..['path'] = local.baseDir
                ..['cover'] = 'file://${local.coverFile.path}'
                ..['images'] = {
                  'ch1': ['a', 'b'],
                  'ch2': ['c', 'd'],
                }
                ..['missingImages'] = {
                  'ch1': [1],
                  'ch2': [1],
                }
                ..['awaitingMissingPages'] = true,
            )!;
            manager.downloadingTasks.add(task);
            final failedWrite = _FailRepairQueueWrite(
              shouldFail: (contents) => (jsonDecode(contents) as List).any(
                (entry) => entry['awaitingMissingPages'] == true,
              ),
            );
            await IOOverrides.runWithIOOverrides(() async {
              await task.retryFailures(chapter: 'ch1', page: 1);
              await task.pendingCleanup.timeout(_queueDeadline);
              await manager.pendingDownloadTaskWrites;
            }, failedWrite);
            final checkpoint = failedWrite.previousSnapshot!;
            expect(task.isError, isTrue);
            expect(manager.find(id, local.comicType)!.downloadedChapters, [
              'ch1',
            ]);
            if (!published) {
              // 恢复写库前的旧缺页记录，磁盘上已完成的页不变。
              await manager.add(local);
              expect(manager.find(id, local.comicType)!.missingImageCount, 2);
            }
            File(
              '${root.path}/downloading_tasks.json',
            ).writeAsStringSync(checkpoint);
            await restartQueue();
            final restored =
                manager.downloadingTasks.single as ImagesDownloadTask;
            expect(restored.progress, 0.75);
            expect(restored.toJson()['totalCount'], 4);
            if (alone) {
              final counts = <int>[];
              void recordMissingCount() {
                if (restored.isAwaitingMissingPages) {
                  counts.add(
                    manager.find(id, local.comicType)!.missingImageCount,
                  );
                }
              }

              manager.addListener(recordMissingCount);
              try {
                await manager.resumeTask(restored);
                await restored.pendingCleanup.timeout(_queueDeadline);
                await manager.pendingDownloadTaskWrites;
                expect(counts, [1]);
                expect(manager.downloadingTasks, [restored]);
                expect(manager.activeDownloadTask, isNull);
              } finally {
                manager.removeListener(recordMissingCount);
              }
            }
            final next = _QueuedTask();
            manager.addTask(next);
            await restored.pendingCleanup.timeout(_queueDeadline);
            await manager.pendingDownloadTaskWrites;
            expect(next.resumes, 1);
            expect(restored.isAwaitingMissingPages, isTrue);
            expect(restored.failureDetails.keys, [('ch2', 1)]);
            expect(lists, ['ch1']);
            expect(images, ['ch1-1']);
            expect(manager.find(id, local.comicType)!.incompleteChapters.keys, [
              'ch2',
            ]);
            next.pause();
            manager.removeTask(next);
            await restored.retryFailures(chapter: 'ch2', page: 1);
            await restored.pendingCleanup.timeout(_queueDeadline);
            expect(lists, ['ch1', 'ch2']);
            expect(images, ['ch1-1', 'ch2-1']);
            expect(manager.downloadingTasks, isEmpty);
          },
        );
      }

      test('补页目录暂缺时保留两个章节，改选另一章后立即发布并保留原图集错误', () async {
        const id = 'repair-other-chapter';
        const catalog = {'ch1': 'One', 'ch2': 'Two'};
        final missing = IncompleteChapter(pageCount: 2, missing: [1]);
        final local = await seedIncompleteBook(id, catalog, {
          'ch1': missing,
          'ch2': missing,
        });
        var omitSecond = false;
        final requests = <String?>[];
        configureImages(
          (_, chapter) async {
            requests.add(chapter);
            if (chapter == 'ch1') throw StateError('private');
            return const Res(['first', 'second']);
          },
          info: (_) async =>
              Res(details(id, catalog: omitSecond ? {'ch1': 'One'} : catalog)),
        );
        final task = ImagesDownloadTask.repair(local);
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        final original = task.failureDetails;
        expect(
          original.keys,
          unorderedEquals([('ch1', null), ('ch1', 1), ('ch2', 1)]),
        );
        omitSecond = true;
        await task.retryFailures(chapter: 'ch1');
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isError, isTrue);
        expect(task.failureDetails, original);
        expect(task.comic!.chapters!.ids, ['ch1', 'ch2']);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.failureDetails, original);
        omitSecond = false;
        await restored.retryFailures(chapter: 'ch2', page: 1);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['ch1', 'ch2']);
        expect(
          restored.failureDetails.keys,
          unorderedEquals([('ch1', null), ('ch1', 1)]),
        );
        expect(restored.progress, 0.75);
        expect(manager.find(id, local.comicType)!.downloadedChapters, ['ch2']);
        await restartQueue();
        final queued = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(queued.progress, 0.75);
        expect(queued.failureDetails, restored.failureDetails);
        expect(manager.find(id, local.comicType)!.incompleteChapters.keys, [
          'ch1',
        ]);
      });

      test('并发后页先失败，立即暂停重启后只重试该页', () async {
        appdata.settings['downloadThreads'] = 2;
        final slow = StreamController<ImageDownloadProgress>.broadcast();
        addTearDown(slow.close);
        final requests = <String>[];
        var available = false;
        configureImages((_, _) async => const Res(['slow', 'bad', 'later']));
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              requests.add(image);
              if (available) return Stream.value(imageData);
              if (image == 'slow') return slow.stream;
              return _missingImage(image);
            };
        final task = imageTask('parallel-pause');
        manager.addTask(task);
        await _waitForDownload(
          () => slow.hasListener && task.failureDetails.containsKey(('', 1)),
        );
        await manager.pauseTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.failureDetails.keys, [('', 1)]);
        available = true;
        await restored.retryFailures(chapter: '', page: 1);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['slow', 'bad', 'bad']);
        expect(restored.failureDetails, isEmpty);
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['slow', 'bad', 'bad', 'slow', 'later']);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('无效图片只清理该响应缓存，单页重试能取得新内容', () async {
        configureImages((_, _) async => const Res(['good', 'bad']));
        final cache = CacheManager();
        await cache.writeCache('good-key', png);
        await cache.writeCache('bad-key', [60, 62]);
        final requests = <String>[];
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) async* {
              requests.add(image);
              final file = await cache.findCache('$image-key');
              final bytes = file == null ? png : await file.readAsBytes();
              yield ImageDownloadProgress(
                currentBytes: bytes.length,
                totalBytes: bytes.length,
                imageBytes: bytes,
                diskCacheKey: '$image-key',
              );
            };
        final task = imageTask('invalid-cache');
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.failureDetails.keys, [('', 1)]);
        expect(await cache.findCache('bad-key'), isNull);
        expect(await cache.findCache('good-key'), isNotNull);
        await task.retryFailures(chapter: '', page: 1);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['good', 'bad', 'bad']);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('未跳过坏图时单页重试保留后续工作，不恢复手动暂停项', () async {
        final requests = <String>[];
        configureImages((_, _) async => const Res(['good', 'bad', 'later']));
        var failed = true;
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              requests.add(image);
              return failed && image == 'bad'
                  ? _missingImage(image)
                  : Stream.value(imageData);
            };
        final task = imageTask('no-skip');
        final paused = imageTask('manual')..isPausedByUser = true;
        manager.downloadingTasks.add(paused);
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isError, isTrue);
        expect(task.failureDetails.keys, [('', 1)]);
        expect(requests, ['good', 'bad']);
        await restartQueue();
        final restored = manager.downloadingTasks
            .whereType<ImagesDownloadTask>()
            .last;
        expect(restored.failureDetails.keys, [('', 1)]);
        failed = false;
        await restored.retryFailures(chapter: '', page: 1);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['good', 'bad', 'bad']);
        expect(restored.failureDetails, isEmpty);
        expect(restored.isPaused, isTrue);
        expect(manager.activeDownloadTask, isNull);
        expect(manager.find(task.id, task.comicType), isNull);
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(requests, ['good', 'bad', 'bad', 'later']);
        expect(manager.find(task.id, task.comicType)!.isIncomplete, isFalse);
        expect(manager.downloadingTasks.single.id, 'manual');
        expect(manager.downloadingTasks.single.isPausedByUser, isTrue);
      });

      test('图集失败只重取所选图集，剩余页面和章节由继续下载处理', () async {
        final lists = <String?>[];
        final images = <String>[];
        var fail = true;
        configureImages((_, chapter) async {
          lists.add(chapter);
          if (fail) throw StateError('cookie=private-value');
          return Res(['$chapter-page']);
        });
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              images.add(image);
              return Stream.value(imageData);
            };
        final task = imageTask('list-error', chapterCount: 2);
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.failureDetails.keys, [('ch1', null)]);
        expect(jsonEncode(task.toJson()), isNot(contains('private-value')));
        fail = false;
        await task.retryFailures(chapter: 'ch1');
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(lists, ['ch1', 'ch1']);
        expect(images, isEmpty);
        expect(manager.downloadingTasks.single, same(task));
        expect(manager.find(task.id, task.comicType), isNull);
        await manager.resumeTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(lists, ['ch1', 'ch1', 'ch2']);
        expect(images, ['ch1-page', 'ch2-page']);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('旧缺页队列定向补页防重复点击，暂停重启不扩大范围，取消保留已入库页面', () async {
        const id = 'paused-target';
        const catalog = {'ch1': 'One'};
        final local = await seedIncompleteBook(id, catalog, {
          'ch1': IncompleteChapter(pageCount: 3, missing: [1, 2]),
        });
        configureImages(
          (_, _) async => const Res(['first', 'second', 'third']),
          info: (_) async => Res(details(id, catalog: catalog)),
        );
        final snapshot = imageTask(id, chapterCount: 1).toJson()
          ..['path'] = local.baseDir
          ..['cover'] = 'file://${local.coverFile.path}'
          ..['images'] = {
            'ch1': ['first', 'second', 'third'],
          }
          ..['missingImages'] = {
            'ch1': [1, 2],
          }
          ..['awaitingMissingPages'] = true;
        final task = ImagesDownloadTask.fromJson(snapshot)!;
        manager.downloadingTasks.add(task);
        final requests = <String>[];
        final stream = StreamController<ImageDownloadProgress>.broadcast();
        addTearDown(stream.close);
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              requests.add(image);
              return stream.stream;
            };
        expect(
          task.failureDetails.keys,
          unorderedEquals([('ch1', 1), ('ch1', 2)]),
        );
        await task.retryFailures(chapter: 'ch1', page: 2);
        await task.retryFailures(chapter: 'ch1', page: 1);
        await _waitForDownload(() => stream.hasListener);
        await manager.pauseTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        await manager.resumeTask(restored);
        await _waitForDownload(() => stream.hasListener);
        expect(requests, ['third', 'third']);
        restored.cancel();
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(manager.downloadingTasks, isEmpty);
        expect(File('${local.baseDir}/ch1/0.png').readAsBytesSync(), png);
        expect(manager.find(id, local.comicType)!.missingImageCount, 2);
      });

      for (final notification in [true, false]) {
        test('图片任务从${notification ? '通知栏' : '下载页'}暂停后新增任务正常完成', () async {
          final started = Completer<void>();
          final stream = StreamController<ImageDownloadProgress>.broadcast(
            onListen: () {
              if (!started.isCompleted) started.complete();
            },
          );
          addTearDown(() => stream.close());
          final listRequests = <String>[];
          configureImages((id, _) async {
            listRequests.add(id);
            return Res(['$id-page']);
          });
          ImageDownloader.debugLoadComicImageUnwrapped =
              (_, _, id, _, {target}) =>
                  id == 'image-a' ? stream.stream : Stream.value(imageData);

          final first = imageTask('image-a');
          const channel = MethodChannel('venera/downloads');
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          final foreground = Completer<Map<dynamic, dynamic>>();
          AndroidDownloads? service;
          if (notification) {
            messenger.setMockMethodCallHandler(channel, (call) async {
              if (call.method != 'start') return null;
              if (!foreground.isCompleted) {
                foreground.complete(call.arguments as Map);
              }
              return true;
            });
            service = AndroidDownloads(manager: manager, channel: channel)
              ..start();
            addTearDown(() async {
              await service!.close();
              messenger.setMockMethodCallHandler(channel, null);
            });
          }

          manager.addTask(first);
          await started.future.timeout(_queueDeadline);
          if (notification) {
            final start = await foreground.future.timeout(_queueDeadline);
            final delivered = Completer<void>();
            const codec = StandardMethodCodec();
            messenger.handlePlatformMessage(
              channel.name,
              codec.encodeMethodCall(
                MethodCall('stopped', {
                  ...start,
                  'reason': 'notification_pause',
                }),
              ),
              (_) => delivered.complete(),
            );
            await delivered.future.timeout(_queueDeadline);
          } else {
            await manager.pauseTask(first);
          }
          await first.pendingCleanup.timeout(_queueDeadline);
          expect(first.isPausedByUser, isTrue);
          final checkpoint =
              jsonDecode(
                    File(
                      '${root.path}/downloading_tasks.json',
                    ).readAsStringSync(),
                  )
                  as List;
          expect(checkpoint.single['pausedByUser'], isTrue);
          if (!notification) await restartQueue();
          final paused = manager.downloadingTasks.single;
          expect(paused.isPausedByUser, isTrue);
          expect(paused.isPaused, isTrue);

          final second = imageTask('image-b');
          manager.addTask(second);
          expect(manager.activeDownloadTask, same(second));
          await second.pendingCleanup.timeout(_queueDeadline);
          expect(manager.find(second.id, second.comicType), isNotNull);
          expect(manager.downloadingTasks.single, same(paused));
          expect(paused.isPaused, isTrue);
          expect(listRequests, ['image-a', 'image-b']);
        });
      }

      test('图片退避后最终失败自动推进，通知暂停标记 B，重试 A 等待 B 停写', () async {
        final firstRequest = Completer<void>();
        final releaseFirst = Completer<void>();
        final secondImage = Completer<void>();
        final stopping = Completer<void>();
        final releaseStop = Completer<void>();
        final stream = StreamController<ImageDownloadProgress>(
          onListen: secondImage.complete,
          onCancel: () {
            stopping.complete();
            return releaseStop.future;
          },
        );
        addTearDown(() async {
          if (!releaseFirst.isCompleted) releaseFirst.complete();
          if (!releaseStop.isCompleted) releaseStop.complete();
          final closed = stream.close();
          if (secondImage.isCompleted) await closed;
        });
        final requests = <String>[];
        var attempts = 0;
        configureImages((id, _) async {
          requests.add(id);
          if (id == 'race-a') {
            attempts++;
            if (attempts == 1) {
              firstRequest.complete();
              await releaseFirst.future;
              throw const SocketException('模拟临时断网');
            }
            if (attempts == 2) throw StateError('模拟最终失败');
          }
          return Res(['$id-page']);
        });
        ImageDownloader.debugLoadComicImageUnwrapped =
            (_, _, id, _, {target}) =>
                id == 'race-b' ? stream.stream : Stream.value(imageData);

        const channel = MethodChannel('venera/downloads');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final sessions = <Map<dynamic, dynamic>>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method != 'start') return null;
          sessions.add(call.arguments as Map);
          return true;
        });
        final downloads = AndroidDownloads(manager: manager, channel: channel)
          ..start();
        addTearDown(() async {
          await downloads.close();
          messenger.setMockMethodCallHandler(channel, null);
        });

        final first = imageTask('race-a');
        final second = imageTask('race-b');
        manager.addTask(first);
        await firstRequest.future.timeout(_queueDeadline);
        manager.addTask(second);
        expect(second.isPaused, isTrue);
        releaseFirst.complete();
        await _waitForDownload(() => first.isWaitingToRetry);
        expect(manager.activeDownloadTask, same(first));
        expect(second.isPaused, isTrue);
        expect(requests, ['race-a']);
        first.retryNow();

        await secondImage.future.timeout(_queueDeadline);
        expect(first.isError, isTrue);
        expect(manager.activeDownloadTask, same(second));
        expect(requests, ['race-a', 'race-a', 'race-b']);
        await _waitForDownload(() => sessions.isNotEmpty);
        final delivered = Completer<void>();
        messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('stopped', {
              ...sessions.last,
              'reason': 'notification_pause',
            }),
          ),
          (_) => delivered.complete(),
        );
        await delivered.future.timeout(_queueDeadline);
        await stopping.future.timeout(_queueDeadline);
        expect(second.isPausedByUser, isTrue);
        expect(first.isPausedByUser, isFalse);
        expect(first.isError, isTrue);
        await manager.resumeTask(first);
        await pumpEventQueue();
        expect(attempts, 2, reason: 'B 停写前不能发出 A 的重试请求');
        releaseStop.complete();
        await first.pendingCleanup.timeout(_queueDeadline);
        expect(attempts, 3);
        expect(manager.find(first.id, first.comicType), isNotNull);
        expect(manager.downloadingTasks.single, same(second));
        expect(second.isPausedByUser, isTrue);
      });

      test('图片队首保留最终错误，下一项成功后可显式重试', () async {
        var failFirst = true;
        final requests = <String>[];
        configureImages((id, _) async {
          requests.add(id);
          if (id == 'image-a' && failFirst) throw StateError('最终失败');
          return Res(['$id-page']);
        });
        final first = imageTask('image-a');
        manager.addTask(first);
        await first.pendingCleanup.timeout(_queueDeadline);
        expect(first.isError, isTrue);
        final failure = first.message;
        expect(manager.currentDownloadTask, same(first));

        final second = imageTask('image-b');
        manager.addTask(second);
        expect(manager.activeDownloadTask, same(second));
        expect(first.message, failure);
        await second.pendingCleanup.timeout(_queueDeadline);
        expect(manager.find(second.id, second.comicType), isNotNull);
        expect(manager.currentDownloadTask, same(first));
        expect(first.isError, isTrue);

        await restartQueue();
        final failed = manager.downloadingTasks.single;
        expect(failed.isError, isTrue);
        expect(failed.message, failure);
        failFirst = false;
        await manager.resumeTask(failed);
        await failed.pendingCleanup.timeout(_queueDeadline);
        expect(manager.find(first.id, first.comicType), isNotNull);
        expect(manager.downloadingTasks, isEmpty);
        expect(requests, ['image-a', 'image-b', 'image-a']);
      });

      for (final (scenario, pause, prequeued) in [
        ('暂停重启后下一项可以完成', true, false),
        ('最终失败后仍可添加下一项', false, false),
        ('最终失败后自动推进已入队的下一项', false, true),
      ]) {
        test('压缩包队首$scenario', () async {
          final previousProxy = appdata.settings['proxy'];
          final previousOverrides = HttpOverrides.current;
          appdata.settings['proxy'] = 'direct';
          HttpOverrides.global = null;
          addTearDown(() {
            appdata.settings['proxy'] = previousProxy;
            HttpOverrides.global = previousOverrides;
          });
          final zip = archive.ZipEncoder().encodeBytes(
            archive.Archive()..addFile(archive.ArchiveFile.bytes('0.png', png)),
          );
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final holding = Completer<void>();
          final release = Completer<void>();
          addTearDown(() async {
            if (!release.isCompleted) release.complete();
            await server.close(force: true);
          });
          var fail = !pause;
          final requests = <String>[];
          server.listen((request) async {
            final id = request.uri.pathSegments.single;
            requests.add(id);
            final response = request.response;
            try {
              if (id == 'archive-a' &&
                  (pause || prequeued) &&
                  !holding.isCompleted) {
                holding.complete();
                await release.future;
              }
              if (id == 'archive-a' && fail) {
                response.statusCode = HttpStatus.notFound;
              } else {
                response.contentLength = zip.length;
                if (request.method == 'GET') {
                  response.statusCode = HttpStatus.partialContent;
                  response.headers.set(
                    HttpHeaders.contentRangeHeader,
                    'bytes 0-${zip.length - 1}/${zip.length}',
                  );
                  response.add(zip);
                }
              }
              await response.close();
            } on HttpException {
              // 暂停可以在服务端回复前关闭连接。
            } on SocketException {
              // 暂停可以在服务端回复前关闭连接。
            }
          });
          ArchiveDownloadTask archiveTask(String id) => ArchiveDownloadTask(
            Uri.http('127.0.0.1:${server.port}', '/$id').toString(),
            details(id),
          );

          final first = archiveTask('archive-a');
          final second = archiveTask('archive-b');
          manager.addTask(first);
          if (prequeued) {
            await holding.future.timeout(_queueDeadline);
            manager.addTask(second);
            expect(manager.activeDownloadTask, same(first));
            expect(second.isPaused, isTrue);
            expect(requests, ['archive-a']);
            release.complete();
            await first.pendingCleanup.timeout(_queueDeadline);
            expect(first.isError, isTrue);
            await second.pendingCleanup.timeout(_queueDeadline);
            expect(
              manager.find(second.id, second.comicType),
              isNotNull,
              reason: second.message,
            );
            expect(manager.downloadingTasks.single, same(first));
            return;
          }
          if (pause) {
            await holding.future.timeout(_queueDeadline);
            await manager.pauseTask(first);
            release.complete();
          }
          await first.pendingCleanup.timeout(_queueDeadline);
          expect(first.isError, !pause);
          expect(first.isPausedByUser, pause);
          await restartQueue();
          final restored = manager.downloadingTasks.single;
          expect(restored, isA<ArchiveDownloadTask>());
          expect(restored.isError, !pause);
          expect(restored.isPausedByUser, pause);
          final firstRequests = requests.where((id) => id == first.id).length;

          manager.addTask(second);
          expect(manager.activeDownloadTask, same(second));
          await second.pendingCleanup.timeout(_queueDeadline);
          expect(
            manager.find(second.id, second.comicType),
            isNotNull,
            reason: second.message,
          );
          expect(manager.downloadingTasks.single, same(restored));
          expect(restored.isPaused, isTrue);
          expect(restored.isError, !pause);
          expect(
            requests.where((id) => id == first.id),
            hasLength(firstRequests),
          );

          if (!pause) {
            fail = false;
            await manager.resumeTask(restored);
            await restored.pendingCleanup.timeout(_queueDeadline);
            expect(
              manager.find(first.id, first.comicType),
              isNotNull,
              reason: restored.message,
            );
            expect(manager.downloadingTasks, isEmpty);
          }
        });
      }

      test('冷恢复后移除暂停、失败和待补页项不会拉起静止队列', () async {
        final requests = <String>[];
        configureImages((id, _) async {
          requests.add(id);
          return const Res(['page']);
        });
        final paused = imageTask('paused')..isPausedByUser = true;
        final failed = ArchiveDownloadTask.fromJson(
          ArchiveDownloadTask(
            'https://example.invalid/failed.zip',
            details('failed'),
          ).toJson()..['errorMessage'] = 'Error: terminal',
        )!;
        final awaiting = ImagesDownloadTask.fromJson(
          imageTask('missing').toJson()
            ..['images'] = {
              '': ['page'],
            }
            ..['missingImages'] = {
              '': [0],
            }
            ..['awaitingMissingPages'] = true,
        )!;
        final cloudPaused = CloudOriginalDownloadTask(
          sourceKey: 'fixture-original',
          comicId: 'cloud-paused',
        )..isPausedByUser = true;
        manager.downloadingTasks.addAll([
          paused,
          failed,
          awaiting,
          cloudPaused,
          imageTask('idle'),
        ]);
        await manager.saveCurrentDownloadingTasks();
        await restartQueue();
        final idle = manager.downloadingTasks.last;
        expect(manager.downloadingTasks[0].isPausedByUser, isTrue);
        expect(manager.downloadingTasks[1].isError, isTrue);
        expect(manager.downloadingTasks[2].isAwaitingMissingPages, isTrue);
        for (final task in manager.downloadingTasks.take(4).toList()) {
          task.cancel();
          await task.pendingCleanup.timeout(_queueDeadline);
          expect(manager.activeDownloadTask, isNull);
          expect(idle.isPaused, isTrue);
        }
        expect(manager.downloadingTasks.single, same(idle));
        expect(requests, isEmpty);
      });

      test('取消运行项后自动跳过失败队首并完成下一项', () async {
        configureImages((id, _) async => Res(['$id-page']));
        final started = Completer<void>();
        final holding = StreamController<ImageDownloadProgress>.broadcast(
          onListen: started.complete,
        );
        addTearDown(() => holding.close());
        ImageDownloader.debugLoadComicImageUnwrapped =
            (_, _, id, _, {target}) =>
                id == 'running' ? holding.stream : Stream.value(imageData);
        final failed = ImagesDownloadTask.fromJson(
          imageTask('failed').toJson()..['errorMessage'] = 'Error: terminal',
        )!;
        manager.downloadingTasks.add(failed);
        final running = imageTask('running');
        final next = imageTask('next');
        manager.addTask(running);
        await started.future.timeout(_queueDeadline);
        manager.addTask(next);
        expect(next.isPaused, isTrue);
        running.cancel();
        expect(manager.activeDownloadTask, same(next));
        await running.pendingCleanup.timeout(_queueDeadline);
        await next.pendingCleanup.timeout(_queueDeadline);

        expect(manager.find(next.id, next.comicType), isNotNull);
        expect(manager.downloadingTasks.single, same(failed));
        expect(failed.isError, isTrue);
      });

      for (final changed in [
        'chapterless',
        'missing',
        'pageCount',
        'laterPageCount',
        'extra',
      ]) {
        test('补页拒绝 $changed，保留原目录和缺页记录', () async {
          final id = 'repair-$changed';
          const localCatalog = {'ch1': '第一章', 'ch2': '第二章'};
          final incomplete = <String, IncompleteChapter>{
            'ch1': IncompleteChapter(pageCount: 2, missing: [1]),
            if (changed == 'missing' || changed == 'laterPageCount')
              'ch2': IncompleteChapter(pageCount: 2, missing: [1]),
          };
          final directory = Directory('${root.path}/$id')..createSync();
          File('${directory.path}/cover.png').writeAsBytesSync(png);
          final first = Directory('${directory.path}/ch1')..createSync();
          final downloaded = File('${first.path}/0.png')..writeAsBytesSync(png);
          final empty = File('${first.path}/1.png')..createSync();
          final second = Directory('${directory.path}/ch2')..createSync();
          final secondPage = File('${second.path}/0.png')
            ..writeAsBytesSync(png);
          final local = LocalComic(
            id: id,
            title: id,
            subtitle: '',
            tags: const [],
            directory: id,
            chapters: const ComicChapters(localCatalog),
            cover: 'cover.png',
            comicType: ComicType.fromKey(sourceKey),
            downloadedChapters: const [],
            incompleteChapters: incomplete,
            createdAt: DateTime(2026),
          );
          await manager.add(local);

          final detailsFromSource = details(
            id,
            catalog: switch (changed) {
              'chapterless' => null,
              'missing' => {'ch1': '第一章'},
              _ => localCatalog,
            },
          );
          final lists = <String?>[];
          configureImages((_, chapter) async {
            lists.add(chapter);
            if (changed == 'laterPageCount' && chapter == 'ch1') {
              return const Res(['one', 'two']);
            }
            return const Res(['one']);
          }, info: (_) async => Res(detailsFromSource));
          final writes = <String>[];
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                writes.add(image);
                return Stream.value(imageData);
              };
          final repair = ImagesDownloadTask.repair(local);
          final task = changed == 'extra'
              ? ImagesDownloadTask.fromJson(
                  repair.toJson()..['chapters'] = ['ch1', 'ch2'],
                )!
              : repair;
          manager.addTask(task);
          await task.pendingCleanup.timeout(_queueDeadline);

          expect(task.isError, isTrue);
          expect(task.message, contains('Download this chapter again'));
          expect(lists, switch (changed) {
            'pageCount' => ['ch1'],
            'laterPageCount' => ['ch1', 'ch2'],
            _ => isEmpty,
          });
          expect(writes, isEmpty);
          expect(downloaded.readAsBytesSync(), png);
          expect(secondPage.readAsBytesSync(), png);
          expect(empty.lengthSync(), 0);
          expect(File('${directory.path}/0.png').existsSync(), isFalse);
          final saved = manager.find(id, local.comicType)!;
          expect(saved.chapters!.toJson(), localCatalog);
          expect(
            saved.incompleteChapters.map(
              (id, chapter) => MapEntry(id, chapter.toJson()),
            ),
            incomplete.map((id, chapter) => MapEntry(id, chapter.toJson())),
          );
        });
      }

      test('重启后只补追加任务的 ch2，旧 ch1 缺页保留且进度使用新范围', () async {
        const id = 'appended-repair';
        const catalog = {'ch1': '旧章', 'ch2': '追加章', 'ch3': '完整追加章'};
        final oldMissing = IncompleteChapter(pageCount: 3, missing: [1, 2]);
        final local = await seedIncompleteBook(id, catalog, {
          'ch1': oldMissing,
        });
        final comic = details(id, catalog: catalog);
        final enteredRepair = Completer<void>();
        final releaseDetails = Completer<void>();
        addTearDown(() {
          if (!releaseDetails.isCompleted) releaseDetails.complete();
        });
        final requests = <String?>[];
        configureImages(
          (_, chapter) async {
            requests.add(chapter);
            return Res(
              chapter == 'ch2'
                  ? ['ch2-first', 'ch2-missing']
                  : ['ch3-1', 'ch3-2', 'ch3-3', 'ch3-4'],
            );
          },
          info: (_) async {
            if (!enteredRepair.isCompleted) enteredRepair.complete();
            await releaseDetails.future;
            return Res(comic);
          },
        );
        var allowMissingPage = false;
        final images = <String>[];
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              images.add(image);
              if (image == 'ch2-missing' && !allowMissingPage) {
                return _missingImage(image);
              }
              return Stream.value(imageData);
            };

        final task = ImagesDownloadTask(
          source: ComicSource.find(sourceKey)!,
          comicId: id,
          comic: comic,
          chapters: ['ch2', 'ch3'],
          skipUnavailableImages: true,
        );
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isAwaitingMissingPages, isTrue);
        expect(task.toJson()['downloadedCount'], 5);
        expect(
          manager.find(id, local.comicType)!.incompleteChapters.keys,
          unorderedEquals(['ch1', 'ch2']),
        );

        await manager.resumeTask(task);
        await enteredRepair.future.timeout(_queueDeadline);
        final snapshot =
            jsonDecode(
                  File(
                    '${root.path}/downloading_tasks.json',
                  ).readAsStringSync(),
                )
                as List;
        expect(snapshot.single['chapters'], ['ch2']);
        expect(snapshot.single['downloadedCount'], 0);
        expect(snapshot.single['chapter'], 0);
        expect(snapshot.single['chapterDownloadedCount'], isNull);
        await manager.pauseTask(task);
        releaseDetails.complete();
        await task.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.progress, 0);
        expect(restored.chapterProgress?.number, 1);
        expect(restored.chapterProgress?.total, 1);
        expect(restored.chapterProgress?.downloadedPages, isNull);

        allowMissingPage = true;
        final firstRetryImage = images.length;
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        final repaired = manager.find(id, local.comicType)!;
        expect(restored.isError, isFalse, reason: restored.message);
        expect(repaired.incompleteChapters.keys, ['ch1']);
        expect(
          repaired.incompleteChapters['ch1']!.toJson(),
          oldMissing.toJson(),
        );
        expect(repaired.downloadedChapters, unorderedEquals(['ch2', 'ch3']));
        expect(requests, ['ch2', 'ch3', 'ch2']);
        expect(images.skip(firstRetryImage), ['ch2-missing']);
        expect(manager.downloadingTasks, isEmpty);
      });

      for (final recovery in ['直接重试', '重启', '截断文件', '缺少发布凭据']) {
        test('补页写库后出队落盘失败（$recovery）', () async {
          const id = 'published-repair';
          const catalog = {'ch1': '第一章'};
          final local = await seedIncompleteBook(id, catalog, {
            'ch1': IncompleteChapter(pageCount: 2, missing: [1]),
          });
          final comic = details(id, catalog: catalog);
          var detailsReads = 0;
          var pageListReads = 0;
          final images = <String>[];
          configureImages(
            (_, _) async {
              pageListReads++;
              return const Res(['existing', 'missing']);
            },
            info: (_) async {
              detailsReads++;
              return Res(comic);
            },
          );
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                images.add(image);
                return Stream.value(imageData);
              };

          final task = ImagesDownloadTask.repair(local);
          final failedWrite = _FailRepairQueueWrite();
          await IOOverrides.runWithIOOverrides(() async {
            manager.addTask(task);
            await task.pendingCleanup.timeout(_queueDeadline);
            await manager.pendingDownloadTaskWrites;
          }, failedWrite);

          final checkpoint = failedWrite.previousSnapshot!;
          final saved = manager.find(id, local.comicType)!;
          expect(saved.incompleteChapters, isEmpty);
          expect(saved.downloadedChapters, ['ch1']);
          expect(manager.downloadingTasks.single, same(task));
          expect(task.isError, isTrue);
          expect(task.message, contains('test repair queue write failure'));
          expect(task.toJson()['repairCompletion'], isNotNull);
          final repairedPage = File('${local.baseDir}/ch1/1.png');
          expect(repairedPage.readAsBytesSync(), png);

          if (recovery != '直接重试') {
            final stored = jsonDecode(checkpoint) as List;
            // 使用写库前的最后一份快照模拟进程在出队落盘前退出。
            if (recovery == '缺少发布凭据') {
              (stored.single as Map).remove('repairCompletion');
            } else if (recovery == '重启') {
              (stored.single['repairCompletion'] as Map).remove('missingPages');
            }
            File(
              '${root.path}/downloading_tasks.json',
            ).writeAsStringSync(jsonEncode(stored));
            await restartQueue();
          }
          if (recovery == '截断文件') repairedPage.writeAsBytesSync([7]);

          final db = sqlite3.open('${root.path}/local.db');
          db.execute("""
            CREATE TRIGGER reject_repair_republication BEFORE UPDATE ON comics
            BEGIN SELECT RAISE(ABORT, 'republication forbidden'); END;
          """);
          db.close();

          final restored =
              manager.downloadingTasks.single as ImagesDownloadTask;
          await manager.resumeTask(restored);
          await restored.pendingCleanup.timeout(_queueDeadline);
          final expectRejection = recovery == '截断文件' || recovery == '缺少发布凭据';
          if (expectRejection) {
            expect(manager.downloadingTasks.single, same(restored));
            expect(restored.isError, isTrue);
            expect(
              restored.message,
              contains(
                recovery == '截断文件'
                    ? 'Downloaded pages are missing from storage'
                    : 'Download this chapter again',
              ),
            );
            expect(
              repairedPage.readAsBytesSync(),
              recovery == '截断文件' ? [7] : png,
            );
          } else {
            expect(restored.isError, isFalse, reason: restored.message);
            expect(manager.downloadingTasks, isEmpty);
            expect(repairedPage.readAsBytesSync(), png);
          }
          expect(
            manager.find(id, local.comicType)!.incompleteChapters,
            isEmpty,
          );
          expect(detailsReads, recovery == '缺少发布凭据' ? 2 : 1);
          expect(pageListReads, 1);
          expect(images, ['missing']);
        });
      }

      for (final restart in [false, true]) {
        test('部分补页写库后恢复，${restart ? '重启' : '直接重试'}仅续补 ch2', () async {
          const id = 'partially-published-repair';
          const catalog = {'ch1': '第一章', 'ch2': '第二章'};
          final incomplete = IncompleteChapter(pageCount: 2, missing: [1]);
          final local = await seedIncompleteBook(id, catalog, {
            'ch1': incomplete,
            'ch2': incomplete,
          });
          final lists = <String?>[];
          configureImages((_, chapter) async {
            lists.add(chapter);
            return Res(['$chapter-first', '$chapter-missing']);
          }, info: (_) async => Res(details(id, catalog: catalog)));
          var ch2Available = false;
          final images = <String>[];
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                images.add(image);
                return image == 'ch2-missing' && !ch2Available
                    ? _missingImage(image)
                    : Stream.value(imageData);
              };

          final task = ImagesDownloadTask.repair(local)
            ..skipUnavailableImages = true;
          final failedWrite = _FailRepairQueueWrite(
            shouldFail: (contents) => (jsonDecode(contents) as List).any(
              (entry) => entry['awaitingMissingPages'] == true,
            ),
          );
          await IOOverrides.runWithIOOverrides(() async {
            manager.addTask(task);
            await task.pendingCleanup.timeout(_queueDeadline);
            await manager.pendingDownloadTaskWrites;
          }, failedWrite);

          expect(task.isError, isTrue);
          expect(task.message, contains('test repair queue write failure'));
          final saved = manager.find(id, local.comicType)!;
          expect(saved.downloadedChapters, ['ch1']);
          expect(saved.incompleteChapters.keys, ['ch2']);
          expect(saved.incompleteChapters['ch2']!.missing, [1]);
          final repairedPage = File('${local.baseDir}/ch1/1.png');
          expect(repairedPage.readAsBytesSync(), png);
          final checkpoint = failedWrite.previousSnapshot!;
          final snapshot = (jsonDecode(checkpoint) as List).single as Map;
          expect(snapshot['chapters'], ['ch1', 'ch2']);
          expect(snapshot['repairCompletion']['missingPages'], {
            'ch2': [1],
          });
          if (restart) {
            // 恢复写库成功后、队列再次落盘前磁盘上的快照。
            File(
              '${root.path}/downloading_tasks.json',
            ).writeAsStringSync(checkpoint);
            await restartQueue();
          }

          ch2Available = true;
          final restored =
              manager.downloadingTasks.single as ImagesDownloadTask;
          await manager.resumeTask(restored);
          await restored.pendingCleanup.timeout(_queueDeadline);
          expect(restored.isError, isFalse, reason: restored.message);
          expect(restored.chapters, ['ch2']);
          expect(manager.downloadingTasks, isEmpty);
          final repaired = manager.find(id, local.comicType)!;
          expect(repaired.downloadedChapters, ['ch1', 'ch2']);
          expect(repaired.incompleteChapters, isEmpty);
          expect(lists, ['ch1', 'ch2', 'ch2']);
          expect(images, ['ch1-missing', 'ch2-missing', 'ch2-missing']);
          expect(repairedPage.readAsBytesSync(), png);
          expect(File('${local.baseDir}/ch2/1.png').readAsBytesSync(), png);
        });
      }

      test('补页凭据落盘后写库失败，恢复拒绝一字节截断页', () async {
        const id = 'unpublished-repair';
        const catalog = {'ch1': '第一章'};
        final local = await seedIncompleteBook(id, catalog, {
          'ch1': IncompleteChapter(pageCount: 2, missing: [1]),
        });
        final lists = <String?>[];
        configureImages((_, chapter) async {
          lists.add(chapter);
          return const Res(['existing', 'missing']);
        }, info: (_) async => Res(details(id, catalog: catalog)));
        final db = sqlite3.open('${root.path}/local.db');
        addTearDown(db.close);
        db.execute("""
          CREATE TRIGGER reject_repair_publication BEFORE UPDATE ON comics
          BEGIN SELECT RAISE(ABORT, 'test repair publication failure'); END;
        """);

        final task = ImagesDownloadTask.repair(local);
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isError, isTrue);
        expect(task.message, contains('test repair publication failure'));
        expect(
          manager.find(id, local.comicType)!.incompleteChapters['ch1']!.missing,
          [1],
        );
        db.execute('DROP TRIGGER reject_repair_publication');
        final page = File('${local.baseDir}/ch1/1.png');
        expect(page.readAsBytesSync(), png);
        page.writeAsBytesSync([7]);

        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.toJson()['repairCompletion'], isNotNull);
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(restored.isError, isTrue);
        expect(
          restored.message,
          contains('Downloaded pages are missing from storage'),
        );
        expect(manager.downloadingTasks.single, same(restored));
        expect(page.readAsBytesSync(), [7]);
        expect(lists, ['ch1']);
        final unchanged = manager.find(id, local.comicType)!;
        expect(unchanged.downloadedChapters, isEmpty);
        expect(unchanged.incompleteChapters['ch1']!.missing, [1]);
        expect(restored.toJson()['repairCompletion'], isNotNull);

        page.writeAsBytesSync(png);
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(restored.isError, isFalse, reason: restored.message);
        expect(manager.downloadingTasks, isEmpty);
        expect(manager.find(id, local.comicType)!.downloadedChapters, ['ch1']);
        expect(manager.find(id, local.comicType)!.incompleteChapters, isEmpty);
      });

      test('从书库补页认可唯一的已索引章，未下载的源别名仍然拒绝', () async {
        const id = 'indexed-alias-repair';
        const catalog = {'a/b': '第一章', 'a:b': '别名章'};
        final comic = details(id, catalog: catalog);
        final lists = <String?>[];
        configureImages((_, chapter) async {
          lists.add(chapter);
          return const Res(['existing', 'missing']);
        }, info: (_) async => Res(comic));
        var available = false;
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) => image == 'missing' && !available
            ? _missingImage(image)
            : Stream.value(imageData);
        ImagesDownloadTask chapterTask(String chapter) => ImagesDownloadTask(
          source: ComicSource.find(sourceKey)!,
          comicId: id,
          comic: comic,
          chapters: [chapter],
          skipUnavailableImages: true,
        );

        final initial = chapterTask('a/b');
        manager.addTask(initial);
        await initial.pendingCleanup.timeout(_queueDeadline);
        expect(initial.isAwaitingMissingPages, isTrue);
        final indexed = manager.find(id, initial.comicType)!;
        expect(indexed.incompleteChapters.keys, ['a/b']);
        final firstPage = File('${indexed.baseDir}/a_b/0.png');
        expect(firstPage.readAsBytesSync(), png);
        initial.cancel();
        await initial.pendingCleanup.timeout(_queueDeadline);
        expect(manager.downloadingTasks, isEmpty);
        expect(firstPage.readAsBytesSync(), png);

        available = true;
        final repair = ImagesDownloadTask.repair(indexed);
        manager.addTask(repair);
        await repair.pendingCleanup.timeout(_queueDeadline);
        expect(repair.isError, isFalse, reason: repair.message);
        expect(manager.downloadingTasks, isEmpty);
        final repaired = manager.find(id, initial.comicType)!;
        expect(repaired.downloadedChapters, ['a/b']);
        expect(repaired.incompleteChapters, isEmpty);
        final secondPage = File('${indexed.baseDir}/a_b/1.png');
        expect(secondPage.readAsBytesSync(), png);

        final alias = chapterTask('a:b');
        manager.addTask(alias);
        await alias.pendingCleanup.timeout(_queueDeadline);
        expect(alias.isError, isTrue);
        expect(alias.message, contains('use the same directory'));
        expect(lists, ['a/b', 'a/b']);
        expect(firstPage.readAsBytesSync(), png);
        expect(secondPage.readAsBytesSync(), png);
        expect(manager.find(id, alias.comicType)!.downloadedChapters, ['a/b']);
      });

      test('同一任务可续传自有目录，取消后新别名任务不能认领残留页', () async {
        const id = 'residual-alias';
        final local = await seedIncompleteBook(
          id,
          {'ch0': '原章'},
          {
            'ch0': IncompleteChapter(pageCount: 2, missing: [1]),
          },
        );
        const catalog = {'ch0': '原章', 'a/b': '新增 A', 'a:b': '新增 B'};
        final comic = details(id, catalog: catalog);
        final lists = <String?>[];
        configureImages((_, chapter) async {
          lists.add(chapter);
          return const Res(['first', 'held']);
        });
        final waiting = [Completer<void>(), Completer<void>()];
        var subscriptions = 0;
        final held = StreamController<ImageDownloadProgress>.broadcast(
          onListen: () => waiting[subscriptions++].complete(),
        );
        addTearDown(() => held.close());
        ImageDownloader.debugLoadComicImageUnwrapped =
            (page, _, _, _, {target}) =>
                page == 'held' ? held.stream : Stream.value(imageData);

        ImagesDownloadTask chapterTask(String chapter) => ImagesDownloadTask(
          source: ComicSource.find(sourceKey)!,
          comicId: id,
          comic: comic,
          chapters: [chapter],
        );

        final first = chapterTask('a/b');
        manager.addTask(first);
        await waiting[0].future.timeout(_queueDeadline);
        final residue = File('${local.baseDir}/a_b/0.png');
        expect(residue.readAsBytesSync(), png);
        await manager.pauseTask(first);
        await first.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();
        final owner = manager.downloadingTasks.single as ImagesDownloadTask;
        await manager.resumeTask(owner);
        await waiting[1].future.timeout(_queueDeadline);
        expect(owner.isError, isFalse, reason: owner.message);
        owner.cancel();
        await owner.pendingCleanup.timeout(_queueDeadline);
        expect(residue.readAsBytesSync(), png);
        expect(manager.downloadingTasks, isEmpty);

        final alias = chapterTask('a:b');
        manager.addTask(alias);
        await alias.pendingCleanup.timeout(_queueDeadline);
        expect(alias.isError, isTrue);
        expect(alias.message, contains('use the same directory'));
        expect(lists, ['a/b']);
        expect(residue.readAsBytesSync(), png);
        final saved = manager.find(id, local.comicType)!;
        expect(saved.downloadedChapters, isEmpty);
        expect(saved.incompleteChapters.keys, ['ch0']);
      });

      test('没有别名的未知残留目录也不会被新任务认领', () async {
        const id = 'unowned-folder';
        final local = await seedIncompleteBook(
          id,
          {'ch0': '旧章'},
          {
            'ch0': IncompleteChapter(pageCount: 2, missing: [1]),
          },
        );
        final stray = Directory('${local.baseDir}/stray')..createSync();
        final page = File('${stray.path}/0.png')..writeAsBytesSync(png);
        final lists = <String?>[];
        configureImages((_, chapter) async {
          lists.add(chapter);
          return const Res(['page']);
        });
        final task = ImagesDownloadTask(
          source: ComicSource.find(sourceKey)!,
          comicId: id,
          comic: details(id, catalog: {'ch0': '旧章', 'stray': '新增章'}),
          chapters: ['stray'],
        );
        manager.addTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(task.isError, isTrue);
        expect(task.message, contains('directory has no known owner'));
        expect(lists, isEmpty);
        expect(page.readAsBytesSync(), png);
      });

      for (final names in [
        ('a/b', 'a:b'),
        if (Platform.isWindows) ('chapter', 'CHAPTER'),
      ]) {
        for (final storage in ['新任务', '已入库目录', '未入库目录']) {
          test('章节目录冲突 ${names.$1} / ${names.$2}（$storage）', () async {
            final existing = storage != '新任务';
            final indexed = storage == '已入库目录';
            const id = 'chapter-conflict';
            final (first, second) = names;
            final catalog = {first: 'First', second: 'Second'};
            final output = Directory('${root.path}/$id');
            File? original;
            if (existing) {
              final chapterName = LocalManager.getChapterDirectoryName(first);
              Directory(
                '${output.path}/$chapterName',
              ).createSync(recursive: true);
              File('${output.path}/cover.png').writeAsBytesSync(png);
              original = File('${output.path}/$chapterName/0.png')
                ..writeAsBytesSync(png);
              await manager.add(
                LocalComic(
                  id: id,
                  title: id,
                  subtitle: '',
                  tags: const [],
                  directory: id,
                  chapters: ComicChapters(catalog),
                  cover: 'cover.png',
                  comicType: ComicType.fromKey(sourceKey),
                  downloadedChapters: indexed ? [first] : const [],
                  createdAt: DateTime(2026),
                ),
              );
            }
            final lists = <String?>[];
            configureImages((_, chapter) async {
              lists.add(chapter);
              return const Res(['page']);
            });
            final task = ImagesDownloadTask(
              source: ComicSource.find(sourceKey)!,
              comicId: id,
              comic: details(id, catalog: catalog),
              chapters: existing ? [second] : null,
            );
            manager.addTask(task);
            await task.pendingCleanup.timeout(_queueDeadline);

            expect(task.isError, isTrue);
            expect(task.message, contains('use the same directory'));
            expect(lists, isEmpty);
            if (original != null) expect(original.readAsBytesSync(), png);
            expect(
              manager.find(id, task.comicType)?.downloadedChapters,
              indexed ? [first] : (existing ? isEmpty : isNull),
            );
          });
        }
      }

      test('旧快照的 index 不代表成功页数，扫描后写入准确的章内进度', () async {
        const id = 'legacy-page-index';
        final output = Directory('${root.path}/$id')..createSync();
        final cover = File('${output.path}/cover.png')..writeAsBytesSync(png);
        final chapter = Directory('${output.path}/ch1')..createSync();
        for (final index in [0, 2]) {
          File('${chapter.path}/$index.png').writeAsBytesSync(png);
        }
        final fixture = imageTask(id, chapterCount: 1);
        final snapshot = fixture.toJson()
          ..['path'] = output.path
          ..['cover'] = 'file://${cover.path}'
          ..['images'] = {
            'ch1': ['one', 'missing', 'three'],
          }
          ..['missingImages'] = {
            'ch1': [1],
          }
          ..['index'] = 3
          ..['downloadedCount'] = 2
          ..['outputOwnership'] = {
            'directories': ['ch1'],
          };
        final task = ImagesDownloadTask.fromJson(
          jsonDecode(jsonEncode(snapshot)) as Map<String, dynamic>,
        )!;
        expect(task.chapterProgress?.downloadedPages, isNull);
        expect(task.toJson().containsKey('chapterDownloadedCount'), isFalse);
        final started = Completer<void>();
        final images = StreamController<ImageDownloadProgress>.broadcast(
          onListen: started.complete,
        );
        addTearDown(() => images.close());
        ImageDownloader.debugLoadComicImageUnwrapped =
            (page, _, _, _, {target}) {
              expect(page, 'missing');
              return images.stream;
            };

        manager.addTask(task);
        await started.future.timeout(_queueDeadline);
        expect(task.chapterProgress?.downloadedPages, 2);
        await manager.pauseTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();

        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.chapterProgress?.downloadedPages, 2);
        expect(restored.toJson()['chapterDownloadedCount'], 2);
      });

      testWidgets('再次选章时已排队章节不可勾选，下载全部仅向暂停任务追加剩余章节', (tester) async {
        const id = 'append-picker';
        final catalog = details(id, chapterCount: 3);
        await runWidgetIo(tester, () async {
          configureImages((_, chapter) async => Res([chapter!]));
        });
        final task = ImagesDownloadTask(
          source: ComicSource.find(sourceKey)!,
          comicId: id,
          comic: catalog,
          chapters: ['ch2'],
        )..isPausedByUser = true;
        await runWidgetIo(tester, () async {
          manager.addTask(task);
          await manager.pendingDownloadTaskWrites;
        });
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => FilledButton(
                  onPressed: () => downloadComicChapters(context, catalog),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        final queued = tester.widget<CheckboxListTile>(
          find.widgetWithText(CheckboxListTile, 'Chapter 2'),
        );
        expect(queued.value, isTrue);
        expect(queued.onChanged, isNull);
        await tester.tap(find.text('Download All'));
        await tester.pumpAndSettle();
        expect(manager.downloadingTasks.single, same(task));
        expect(task.chapters, ['ch2', 'ch1', 'ch3']);
        expect(task.isPausedByUser, isTrue);
        expect(task.isPaused, isTrue);
        // 在真实 IO 区域排空弹窗发起的写入，并用恢复后的任务核对落盘状态。
        await runWidgetIo(tester, restartQueue);
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.chapters, task.chapters);
        expect(restored.isPausedByUser, isTrue);
      });

      for (final restart in [false, true]) {
        test('下载中追加去重，${restart ? '暂停重启' : '继续下载'}不重复请求已完成页面', () async {
          const id = 'append-running';
          final catalog = details(id, chapterCount: 3);
          final requests = <String>[];
          configureImages((_, chapter) async {
            return Res([if (chapter == 'ch2') 'saved', chapter!]);
          });
          final gate = StreamController<ImageDownloadProgress>.broadcast();
          addTearDown(gate.close);
          var hold = true;
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                requests.add(image);
                if (image == 'ch2' && hold) return gate.stream;
                return Stream.value(imageData);
              };
          var task = ImagesDownloadTask(
            source: ComicSource.find(sourceKey)!,
            comicId: id,
            comic: catalog,
            chapters: ['ch2'],
          );
          manager.addTask(task);
          await _waitForDownload(() => gate.hasListener);
          expect(task.chapterProgress?.downloadedPages, 1);
          expect(
            await task.appendChapters(details('other', chapterCount: 3), [
              'ch1',
            ]),
            0,
          );
          expect(
            await task.appendChapters(catalog, ['ch2', 'ch1', 'ch1', 'absent']),
            1,
          );
          expect(await task.appendChapters(catalog, ['ch1', 'ch2']), 0);
          expect(task.chapters, ['ch2', 'ch1']);
          expect(task.chapterProgress?.downloadedPages, 1);
          expect(manager.downloadingTasks.single, same(task));
          hold = false;
          if (restart) {
            await manager.pauseTask(task);
            await task.pendingCleanup.timeout(_queueDeadline);
            expect(await task.appendChapters(catalog, ['ch3']), 1);
            expect(task.isPausedByUser, isTrue);
            await restartQueue();
            task = manager.downloadingTasks.single as ImagesDownloadTask;
            expect(task.chapters, ['ch2', 'ch1', 'ch3']);
            expect(task.isPausedByUser, isTrue);
            await manager.resumeTask(task);
          } else {
            gate.add(imageData);
            await gate.close();
          }
          await task.pendingCleanup.timeout(_queueDeadline);
          expect(manager.downloadingTasks, isEmpty);
          expect(requests.where((image) => image == 'saved'), hasLength(1));
          expect(requests.where((image) => image == 'ch1'), hasLength(1));
          final book = manager.find(id, task.comicType)!;
          expect(
            book.downloadedChapters,
            unorderedEquals(['ch2', 'ch1', if (restart) 'ch3']),
          );
          expect(book.chapters!.ids, ['ch1', 'ch2', 'ch3']);
          expect(
            await manager.getImages(id, task.comicType, 'ch2'),
            hasLength(2),
          );
        });
      }

      test('章节窗口只预取后两章，重启保留图集并从磁盘续传', () async {
        final chapters = _ChapterRequests();
        addTearDown(chapters.releaseAll);
        configureImages(chapters.load);
        final secondImage = Completer<void>();
        final holdSecondImage =
            StreamController<ImageDownloadProgress>.broadcast(
              onListen: () {
                if (!secondImage.isCompleted) secondImage.complete();
              },
            );
        addTearDown(() => holdSecondImage.close());
        final imageRequests = <String>[];
        var hold = true;
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              imageRequests.add(image);
              if (image == 'ch1-page-2' && hold) return holdSecondImage.stream;
              return Stream.value(imageData);
            };

        final task = imageTask('many-chapters', chapterCount: 6);
        manager.addTask(task);
        await chapters.waitFor(1);
        expect(chapters.ids, ['ch1']);
        chapters.finish(0, ['ch1-page-1', 'ch1-page-2']);
        await secondImage.future.timeout(_queueDeadline);
        await chapters.waitFor(2);
        chapters.finish(1);
        await chapters.waitFor(3);
        chapters.finish(2);
        await _waitForDownload(() => task.toJson()['totalCount'] == 4);
        expect(chapters.ids, ['ch1', 'ch2', 'ch3']);
        expect(task.hasKnownTotalPageCount, isFalse);
        expect(task.progress, 0);
        expect(task.chapterProgress, (
          number: 1,
          total: 6,
          downloadedPages: 1,
          pages: 2,
        ));

        await manager.pauseTask(task);
        await task.pendingCleanup.timeout(_queueDeadline);
        await restartQueue();
        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(restored.toJson()['totalCount'], 4);
        expect((restored.toJson()['images'] as Map).keys, [
          'ch1',
          'ch2',
          'ch3',
        ]);
        expect(restored.chapterProgress, task.chapterProgress);

        hold = false;
        await manager.resumeTask(restored);
        await chapters.waitFor(4);
        expect(chapters.ids, ['ch1', 'ch2', 'ch3', 'ch4']);
        expect(
          imageRequests.where((image) => image == 'ch1-page-1'),
          hasLength(1),
        );
        for (var index = 3; index < 6; index++) {
          await chapters.waitFor(index + 1);
          chapters.finish(index);
        }
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(chapters.maxInFlight, 1);
        expect(restored.progress, 1);
        expect(
          manager.find(restored.id, restored.comicType)?.downloadedChapters,
          chapters.ids,
        );
        expect(manager.downloadingTasks, isEmpty);
      });

      for (final fail in [false, true]) {
        test('${fail ? '显式重试' : '暂停再继续'}丢弃迟到预取且每个任务保持单飞', () async {
          final chapters = _ChapterRequests();
          addTearDown(chapters.releaseAll);
          configureImages(chapters.load);
          final heldImage = StreamController<ImageDownloadProgress>.broadcast();
          final imageStarted = Completer<void>();
          addTearDown(() => heldImage.close());
          final requestedImages = <String>[];
          var restarting = false;
          ImageDownloader.debugLoadComicImageUnwrapped =
              (image, _, _, _, {target}) {
                requestedImages.add(image);
                if (fail && !restarting) {
                  imageStarted.complete();
                  return heldImage.stream;
                }
                return Stream.value(imageData);
              };

          final task = imageTask('retry-chapter-book', chapterCount: 2);
          manager.addTask(task);
          await chapters.waitFor(1);
          chapters.finish(0);
          await chapters.waitFor(2);
          if (fail) {
            await imageStarted.future.timeout(_queueDeadline);
            heldImage.addError(StateError('页面最终失败'));
          } else {
            await _waitForDownload(() => task.chapterProgress?.number == 2);
            await manager.pauseTask(task);
          }
          await task.pendingCleanup.timeout(_queueDeadline);
          expect(task.isError, fail);
          expect(chapters.inFlight, 1);
          expect((task.toJson()['images'] as Map).keys, ['ch1']);

          restarting = true;
          await manager.resumeTask(task);
          expect(chapters.ids, ['ch1', 'ch2']);
          expect(chapters.inFlight, 1);
          chapters.finish(1, ['stale-page']);
          await chapters.waitFor(3);
          expect(chapters.ids, ['ch1', 'ch2', 'ch2']);
          expect((task.toJson()['images'] as Map).keys, ['ch1']);
          chapters.finish(2, ['fresh-page']);
          await task.pendingCleanup.timeout(_queueDeadline);
          expect(chapters.maxInFlight, 1);
          expect(requestedImages, contains('fresh-page'));
          expect(requestedImages, isNot(contains('stale-page')));
          expect(manager.find(task.id, task.comicType), isNotNull);
        });
      }

      test('取消清理不等待旧预取，同一漫画重建后不接受旧结果', () async {
        final chapters = _ChapterRequests();
        addTearDown(chapters.releaseAll);
        configureImages(chapters.load);
        final task = imageTask('replaced-chapter-book', chapterCount: 2);
        manager.addTask(task);
        await chapters.waitFor(1);
        chapters.finish(0);
        await chapters.waitFor(2);
        await _waitForDownload(() => task.chapterProgress?.number == 2);
        final previousOutput = Directory(task.path!);
        task.cancel();
        await task.pendingCleanup.timeout(_queueDeadline);
        expect(previousOutput.existsSync(), isFalse);

        final replacement = imageTask(task.id, chapterCount: 2);
        manager.addTask(replacement);
        await chapters.waitFor(3);
        expect(chapters.ids, ['ch1', 'ch2', 'ch1']);
        chapters.finish(1, ['stale-page']);
        chapters.finish(2);
        await chapters.waitFor(4);
        expect(chapters.ids, ['ch1', 'ch2', 'ch1', 'ch2']);
        expect((task.toJson()['images'] as Map).keys, ['ch1']);
        expect((replacement.toJson()['images'] as Map).keys, ['ch1']);
        chapters.finish(3, ['replacement-page']);
        await replacement.pendingCleanup.timeout(_queueDeadline);
        expect(manager.downloadingTasks, isEmpty);
        expect(manager.find(replacement.id, replacement.comicType), isNotNull);
      });

      test('追加第 2 章期间移除库记录再取消会保留旧封面和第 1 章', () async {
        final output = Directory('${root.path}/existing-book')..createSync();
        final chapter = Directory('${output.path}/ch1')..createSync();
        final cover = File('${output.path}/cover.png')..writeAsBytesSync(png);
        final oldPageBytes = [...png, 7];
        final oldPage = File('${chapter.path}/0.png')
          ..writeAsBytesSync(oldPageBytes);
        final firstNewPage = File('${output.path}/ch2/0.png');
        final secondNewPage = File('${output.path}/ch2/1.png');
        final externalPage = File('${output.path}/ch2/2.png');
        final externalPageBytes = [...png, 8];
        const chapters = ComicChapters({'ch1': '第 1 章', 'ch2': '第 2 章'});
        final local = LocalComic(
          id: 'append-chapter',
          title: 'Existing comic',
          subtitle: '',
          tags: const [],
          directory: 'existing-book',
          chapters: chapters,
          cover: 'cover.png',
          comicType: ComicType(sourceKey.hashCode),
          downloadedChapters: const ['ch1'],
          createdAt: DateTime(2026),
        );
        await manager.add(local);

        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, _) => {
            'loadBytes': (CancelToken _) async => png,
          },
        );
        addTearDown(ImageDownloader.debugResetSourceImageLoading);
        addTearDown(CacheManager.resetForTesting);

        final streamStarted = Completer<void>();
        final stream = StreamController<ImageDownloadProgress>.broadcast(
          onListen: streamStarted.complete,
        );
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) {
              if (image == 'ch2-page-2') return stream.stream;
              if (image == 'ch2-conflicting-page') {
                // 下载扫描后出现的同名文件不属于任务。
                externalPage.writeAsBytesSync(externalPageBytes);
              }
              return Stream.value(imageData);
            };
        final task = ImagesDownloadTask(
          source: _testSource(
            sourceKey,
            loadComicPages: (_, _) async => const Res([
              'ch2-page-1',
              'ch2-new-page',
              'ch2-conflicting-page',
              'ch2-page-2',
            ]),
          ),
          comicId: local.id,
          comic: ComicDetails.fromJson({
            'title': local.title,
            'cover': local.cover,
            'tags': <String, List<String>>{},
            'chapters': chapters.toJson(),
            'sourceKey': sourceKey,
            'comicId': local.id,
          }),
          chapters: const ['ch2'],
        );
        manager.addTask(task);
        try {
          await Future.any([
            streamStarted.future,
            task.debugResumeFuture!,
          ]).timeout(const Duration(seconds: 5));
          expect(streamStarted.isCompleted, isTrue, reason: task.message);
          expect(firstNewPage.readAsBytesSync(), orderedEquals(png));
          expect(secondNewPage.readAsBytesSync(), orderedEquals(png));
          expect(
            externalPage.readAsBytesSync(),
            orderedEquals(externalPageBytes),
          );
          await manager.deleteComic(local, false);
          expect(manager.find(local.id, local.comicType), isNull);
        } finally {
          task.cancel();
          await task.pendingCleanup;
          await stream.close();
        }

        expect(cover.readAsBytesSync(), orderedEquals(png));
        expect(oldPage.readAsBytesSync(), orderedEquals(oldPageBytes));
        expect(firstNewPage.existsSync(), isFalse);
        expect(secondNewPage.existsSync(), isFalse);
        expect(
          externalPage.readAsBytesSync(),
          orderedEquals(externalPageBytes),
        );
      });

      test('无章节漫画返回空清单时保留任务，重试有图后才入库', () async {
        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, _) => {
            'loadBytes': (CancelToken _) async => png,
          },
        );
        addTearDown(ImageDownloader.debugResetSourceImageLoading);
        addTearDown(CacheManager.resetForTesting);
        final requests = <String>[];
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) async* {
              requests.add(image);
              yield imageData;
            };

        var pagesAvailable = false;
        final task = ImagesDownloadTask(
          source: _testSource(
            sourceKey,
            loadComicPages: (_, _) async =>
                pagesAvailable ? const Res(['page-1']) : const Res([]),
          ),
          comicId: 'empty-book',
          comic: ComicDetails.fromJson({
            'title': 'Empty book',
            'cover': 'cover.png',
            'tags': <String, List<String>>{},
            'sourceKey': sourceKey,
            'comicId': 'empty-book',
          }),
          skipUnavailableImages: true,
        );

        manager.addTask(task);
        await task.pendingCleanup;
        expect(task.isError, isTrue);
        expect(
          task.message,
          contains('Comic source returned no chapter images.'),
        );
        expect(manager.downloadingTasks.single, same(task));
        expect(manager.find(task.id, task.comicType), isNull);
        expect(requests, isEmpty);

        pagesAvailable = true;
        await manager.resumeTask(task);
        await task.pendingCleanup;
        expect(requests, ['page-1']);
        expect(
          File('${task.path}/0.png').readAsBytesSync(),
          orderedEquals(png),
        );
        expect(task.progress, 1);
        expect(manager.find(task.id, task.comicType), isNotNull);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('旧队列重取空章节清单并复用正常章节和已下载页面', () async {
        final output = Directory('${root.path}/restored-empty-chapter')
          ..createSync();
        final cover = File('${output.path}/cover.png')..writeAsBytesSync(png);
        Directory('${output.path}/first').createSync();
        final oldPageBytes = [...png, 7];
        final oldPage = File('${output.path}/first/0.png')
          ..writeAsBytesSync(oldPageBytes);

        final chapterRequests = <String?>[];
        ComicSourceManager().remove(sourceKey);
        ComicSourceManager().add(
          _testSource(
            sourceKey,
            loadComicPages: (_, chapter) async {
              chapterRequests.add(chapter);
              return const Res(['second-page']);
            },
          ),
        );
        File('${root.path}/downloading_tasks.json').writeAsStringSync(
          jsonEncode([
            {
              'type': 'ImagesDownloadTask',
              'source': sourceKey,
              'comicId': 'restored-empty-chapter',
              'comic': {
                'title': 'Restored comic with an empty chapter',
                'cover': 'cover.png',
                'tags': <String, List<String>>{},
                'chapters': {'first': 'First', 'second': 'Second'},
                'sourceKey': sourceKey,
                'comicId': 'restored-empty-chapter',
              },
              'path': output.path,
              'cover': 'file://${cover.path}',
              'images': {
                'first': ['first-page'],
                'second': <String>[],
              },
              'outputOwnership': {
                'directories': ['first'],
              },
              'downloadedCount': 1,
              'totalCount': 1,
              'index': 1,
              'chapter': 0,
            },
          ]),
        );
        manager.restoreDownloadingTasks();
        final task = manager.downloadingTasks.single as ImagesDownloadTask;

        final requests = <String>[];
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) async* {
              requests.add(image);
              yield imageData;
            };

        await manager.resumeTask(task);
        await task.pendingCleanup;

        expect(chapterRequests, ['second']);
        expect(requests, ['second-page']);
        expect(oldPage.readAsBytesSync(), orderedEquals(oldPageBytes));
        expect(
          File('${output.path}/second/0.png').readAsBytesSync(),
          orderedEquals(png),
        );
        expect(task.progress, 1);
        expect(manager.find(task.id, task.comicType)!.downloadedChapters, [
          'first',
          'second',
        ]);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('旧快照未记录目录归属时拒绝认领旧文件，允许重新下载', () async {
        const id = 'legacy-unowned-chapter';
        final comic = details(id, chapterCount: 1);
        final output = Directory('${root.path}/$id')..createSync();
        final cover = File('${output.path}/cover.png')..writeAsBytesSync(png);
        Directory('${output.path}/ch1').createSync();
        final oldBytes = [...png, 7];
        final oldPage = File('${output.path}/ch1/0.png')
          ..writeAsBytesSync(oldBytes);
        final lists = <String?>[];
        configureImages((_, chapter) async {
          lists.add(chapter);
          return const Res(['new-page']);
        });
        File('${root.path}/downloading_tasks.json').writeAsStringSync(
          jsonEncode([
            {
              'type': 'ImagesDownloadTask',
              'source': sourceKey,
              'comicId': id,
              'comic': comic.toJson(),
              'path': output.path,
              'cover': 'file://${cover.path}',
              'images': {
                'ch1': ['old-page'],
              },
              'downloadedCount': 1,
              'totalCount': 1,
              'index': 1,
              'chapter': 0,
            },
          ]),
        );
        await restartQueue();

        final restored = manager.downloadingTasks.single as ImagesDownloadTask;
        expect(manager.find(id, restored.comicType), isNull);
        await manager.resumeTask(restored);
        await restored.pendingCleanup.timeout(_queueDeadline);
        expect(restored.isError, isTrue);
        expect(restored.message, contains('directory has no known owner'));
        expect(lists, isEmpty);
        expect(manager.find(id, restored.comicType), isNull);
        expect(oldPage.readAsBytesSync(), oldBytes);
        expect(cover.readAsBytesSync(), png);

        restored.cancel();
        await restored.pendingCleanup.timeout(_queueDeadline);
        final fresh = imageTask(id, chapterCount: 1);
        manager.addTask(fresh);
        await fresh.pendingCleanup.timeout(_queueDeadline);
        expect(fresh.isError, isFalse, reason: fresh.message);
        expect(fresh.path, isNot(output.path));
        expect(File('${fresh.path}/ch1/0.png').readAsBytesSync(), png);
        expect(oldPage.readAsBytesSync(), oldBytes);
        expect(cover.readAsBytesSync(), png);
        expect(lists, ['ch1']);
        expect(manager.find(id, fresh.comicType)!.downloadedChapters, ['ch1']);
        expect(manager.downloadingTasks, isEmpty);
      });

      test('旧队列恢复只补丢失的第 3 页和空白的第 7 页', () async {
        final output = Directory('${root.path}/restored-book')..createSync();
        final cover = File('${output.path}/cover.png')..writeAsBytesSync(png);
        final pages = List.generate(
          10,
          (index) => File('${output.path}/$index.png'),
        );
        for (final page in pages) {
          page.writeAsBytesSync(png);
        }
        pages[2].deleteSync();
        pages[6].writeAsBytesSync([]);
        File('${root.path}/downloading_tasks.json').writeAsStringSync(
          jsonEncode([
            {
              'type': 'ImagesDownloadTask',
              'source': sourceKey,
              'comicId': 'restored-comic',
              'comic': {
                'title': 'Restored comic',
                'subtitle': '',
                'cover': 'cover.png',
                'tags': <String, List<String>>{},
                'chapters': null,
                'sourceKey': sourceKey,
                'comicId': 'restored-comic',
              },
              'path': output.path,
              'cover': 'file://${cover.path}',
              'images': {'': List.generate(10, (index) => 'page-${index + 1}')},
              'downloadedCount': 10,
              'totalCount': 10,
              'index': 10,
              'chapter': 0,
            },
          ]),
        );
        manager.restoreDownloadingTasks();
        final task = manager.downloadingTasks.single as ImagesDownloadTask;

        final requests = <String>[];
        final lastPageStarted = Completer<void>();
        final releaseLastPage = Completer<void>();
        ImageDownloader.debugLoadComicImageUnwrapped =
            (image, _, _, _, {target}) async* {
              requests.add(image);
              if (requests.length == 2) {
                lastPageStarted.complete();
                await releaseLastPage.future;
              }
              yield imageData;
            };

        await manager.resumeTask(task);
        final finished = task.debugResumeFuture!;
        try {
          await Future.any([
            lastPageStarted.future,
            finished,
          ]).timeout(const Duration(seconds: 5));
          expect(requests, unorderedEquals(['page-3', 'page-7']));
          expect(manager.find(task.id, task.comicType), isNull);
          expect(manager.downloadingTasks.single, same(task));
        } finally {
          releaseLastPage.complete();
          await finished;
        }

        expect(requests, unorderedEquals(['page-3', 'page-7']));
        expect(pages[2].readAsBytesSync(), orderedEquals(png));
        expect(pages[6].readAsBytesSync(), orderedEquals(png));
        expect(task.progress, 1);
        expect(manager.find(task.id, task.comicType), isNotNull);
        expect(manager.downloadingTasks, isEmpty);
      });
    },
    skip: isSqliteAvailable() ? false : 'sqlite3 native library is unavailable',
  );

  testWidgets('下载页按章展示失败原因和从 1 开始的页码，提供分项与全部重试', (tester) async {
    final language = appdata.settings['language'];
    appdata.settings['language'] = 'en-US';
    addTearDown(() => appdata.settings['language'] = language);
    final task = ImagesDownloadTask.fromJson({
      'type': 'ImagesDownloadTask',
      'source': sourceKey,
      'comicId': 'detail',
      'comic': {
        'title': 'Details',
        'comicId': 'detail',
        'sourceKey': sourceKey,
        'cover': '',
        'tags': <String, List<String>>{},
        'chapters': {'one': 'First chapter'},
      },
      'images': {
        'one': ['p0', 'p1'],
      },
      'missingImages': {
        'one': [0, 1],
      },
      'awaitingMissingPages': true,
      'failures': [
        {'chapter': 'one', 'page': 0, 'reason': 'access'},
      ],
    })!;
    LocalManager().downloadingTasks.add(task);
    await tester.pumpWidget(const MaterialApp(home: DownloadingPage()));
    await tester.tap(find.text('Download failures'));
    await tester.pumpAndSettle();
    expect(find.text('First chapter'), findsOneWidget);
    expect(find.text('Page 1'), findsOneWidget);
    expect(find.text('Page 2'), findsOneWidget);
    expect(find.text('Sign in or check access permissions'), findsOneWidget);
    expect(find.byTooltip('Retry page'), findsNWidgets(2));
    expect(find.byTooltip('Retry chapter'), findsOneWidget);
    expect(find.text('Retry all failed items'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('旧队列未知错误和无分项明细不显示请求或文件路径', (tester) async {
    final language = appdata.settings['language'];
    appdata.settings['language'] = 'en-US';
    addTearDown(() => appdata.settings['language'] = language);
    final task = ImagesDownloadTask.fromJson({
      'type': 'ImagesDownloadTask',
      'source': sourceKey,
      'comicId': 'legacy',
      'comicTitle': 'Legacy',
      'errorMessage':
          'https://example.invalid/?token=private Cookie: private /private/file',
    })!;
    expect(task.message, 'Download failed');
    expect(jsonEncode(task.toJson()), isNot(contains('private')));
    LocalManager().downloadingTasks.add(task);
    await tester.pumpWidget(const MaterialApp(home: DownloadingPage()));
    await tester.tap(find.text('Download failures'));
    await tester.pumpAndSettle();
    expect(find.textContaining('private', findRichText: true), findsNothing);
    expect(find.text('Download failed', findRichText: true), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('自动跳过失败项时下载页仍可对该任务显式重试', (tester) async {
    final root = Directory.systemTemp.createTempSync('download-error-ui-');
    App.dataPath = root.path;
    final language = appdata.settings['language'];
    appdata.settings['language'] = 'en-US';
    final manager = LocalManager();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await runWidgetIo(tester, () => manager.pendingDownloadTaskWrites);
      appdata.settings['language'] = language;
      root.deleteSync(recursive: true);
    });
    final first = _QueuedTask(id: 'first', failure: '源返回错误');
    final second = _QueuedTask();
    manager.downloadingTasks.add(first);
    manager.addTask(second);
    await tester.pumpWidget(const MaterialApp(home: DownloadingPage()));
    expect(manager.activeDownloadTask, same(second));
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('源返回错误'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(first.resumes, 1);
    expect(first.isError, isFalse);
    expect(second.isPaused, isTrue);
    expect(manager.activeDownloadTask, same(first));
    expect(find.text('Retry'), findsNothing);
  });

  test(
    '入库失败保留下载任务并支持重试',
    () async {
      final root = Directory.systemTemp.createTempSync('download-complete-db-');
      addTearDown(() async {
        LocalManager.resetForTesting();
        await root.delete(recursive: true);
      });
      App.dataPath = App.cachePath = root.path;
      LocalManager.debugSkipComicSourceInit = true;
      final manager = LocalManager();
      await manager.init();
      final task = _CompletedTask('storage-failure');
      final queued = _QueuedTask();
      manager.downloadingTasks.addAll([task, queued]);
      final database = sqlite3.open(
        '${root.path}${Platform.pathSeparator}local.db',
      );
      database.execute('''
        CREATE TRIGGER fail_completed_download
        BEFORE INSERT ON comics
        BEGIN
          SELECT RAISE(ABORT, 'storage failure');
        END;
      ''');
      database.close();

      await expectLater(
        manager.completeTask(task),
        throwsA(isA<SqliteException>()),
      );

      expect(manager.downloadingTasks, [task, queued]);
      expect(queued.resumes, 0);

      final retryDatabase = sqlite3.open(
        '${root.path}${Platform.pathSeparator}local.db',
      );
      retryDatabase.execute('DROP TRIGGER fail_completed_download');
      retryDatabase.close();
      await manager.completeTask(task);

      expect(manager.downloadingTasks, [queued]);
      expect(queued.resumes, 1);
    },
    skip: isSqliteAvailable() ? false : 'sqlite3 native library is unavailable',
  );

  test(
    '队列保存失败恢复下载任务并支持重试',
    () async {
      final root = Directory.systemTemp.createTempSync('download-complete-io-');
      addTearDown(() async {
        LocalManager.resetForTesting();
        await root.delete(recursive: true);
      });
      App.dataPath = App.cachePath = root.path;
      LocalManager.debugSkipComicSourceInit = true;
      final manager = LocalManager();
      await manager.init();
      final task = _CompletedTask('checkpoint-failure');
      final queued = _QueuedTask();
      manager.downloadingTasks.addAll([task, queued]);
      final blockedPath = File('${root.path}${Platform.pathSeparator}blocked')
        ..writeAsStringSync('not a directory');
      App.dataPath = blockedPath.path;

      await expectLater(
        manager.completeTask(task),
        throwsA(isA<FileSystemException>()),
      );

      expect(manager.downloadingTasks, [task, queued]);
      expect(queued.resumes, 0);

      App.dataPath = root.path;
      await manager.completeTask(task);

      expect(manager.downloadingTasks, [queued]);
      expect(queued.resumes, 1);
    },
    skip: isSqliteAvailable() ? false : 'sqlite3 native library is unavailable',
  );
}

Stream<ImageDownloadProgress> _missingImage(
  String image, {
  int statusCode = 404,
}) {
  final request = RequestOptions(path: image);
  return Stream.error(
    DioException.badResponse(
      statusCode: statusCode,
      requestOptions: request,
      response: Response(requestOptions: request, statusCode: statusCode),
    ),
  );
}

final class _FailRepairQueueWrite extends IOOverrides {
  _FailRepairQueueWrite({this.shouldFail = _emptyQueue});

  static bool _emptyQueue(String contents) => contents == '[]';

  final bool Function(String) shouldFail;
  String? previousSnapshot;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('downloading_tasks.json.new')
        ? _RepairQueueFile(file, this)
        : file;
  }
}

class _RepairQueueFile extends Fake implements File {
  _RepairQueueFile(this.file, this.failure);

  final File file;
  final _FailRepairQueueWrite failure;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    if (failure.previousSnapshot == null && failure.shouldFail(contents)) {
      final target = file.path.substring(0, file.path.length - '.new'.length);
      failure.previousSnapshot = File(target).readAsStringSync();
      throw FileSystemException('test repair queue write failure', file.path);
    }
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) => file.rename(newPath);
}

const _queueDeadline = Duration(seconds: 8);

Future<void> _waitForDownload(bool Function() condition) async {
  final wait = Stopwatch()..start();
  while (!condition()) {
    if (wait.elapsed > _queueDeadline) {
      fail('下载任务未在时限内到达期望状态');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _ChapterRequests {
  final ids = <String>[];
  final _results = <Completer<Res<List<String>>>>[];
  int inFlight = 0;
  int maxInFlight = 0;

  Future<Res<List<String>>> load(String _, String? chapter) async {
    ids.add(chapter!);
    final gate = Completer<Res<List<String>>>();
    _results.add(gate);
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      return await gate.future;
    } finally {
      inFlight--;
    }
  }

  Future<void> waitFor(int count) =>
      _waitForDownload(() => ids.length >= count);

  void finish(int index, [List<String>? pages]) =>
      _results[index].complete(Res(pages ?? ['${ids[index]}-page']));

  void releaseAll() {
    for (var i = 0; i < _results.length; i++) {
      if (!_results[i].isCompleted) finish(i);
    }
  }
}

class _QueuedTask extends DownloadTask {
  _QueuedTask({this.id = 'next', this.failure});

  @override
  final String id;
  String? failure;
  int resumes = 0;
  bool _paused = true;
  @override
  bool get isPaused => _paused;
  @override
  bool get isError => failure != null;
  @override
  double get progress => 0;
  @override
  int get speed => 0;
  @override
  String get title => 'Next comic';
  @override
  String? get cover => null;
  @override
  String get message => failure ?? '';
  @override
  ComicType get comicType => ComicType.local;
  @override
  void resume() {
    resumes++;
    failure = null;
    _paused = false;
  }

  @override
  void pause() {
    _paused = true;
  }

  @override
  void cancel() {
    _paused = true;
  }

  @override
  Map<String, dynamic> toJson() => {'type': 'queue-test'};
  @override
  LocalComic toLocalComic() => throw UnimplementedError();
}

class _CompletedTask extends _QueuedTask {
  _CompletedTask(String id) : super(id: id);

  @override
  LocalComic toLocalComic() => LocalComic(
    id: id,
    title: 'Completed $id',
    subtitle: '',
    tags: const [],
    directory: id,
    chapters: null,
    cover: '',
    comicType: ComicType.local,
    downloadedChapters: const [],
    createdAt: DateTime(2026),
  );
}

ComicSource _testSource(
  String key, {
  LoadComicFunc? loadComicInfo,
  LoadComicPagesFunc? loadComicPages,
}) {
  return ComicSource(
    'Test Source',
    key,
    null,
    null,
    null,
    null,
    const [],
    null,
    null,
    loadComicInfo,
    null,
    loadComicPages,
    null,
    null,
    '',
    '',
    '1.0.0',
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    null,
    false,
    false,
    null,
    null,
  );
}
