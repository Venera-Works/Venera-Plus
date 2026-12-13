import 'dart:convert';
import 'package:dio/dio.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/app_runtime/android_downloads.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/images.dart';

import '../../support/sqlite.dart';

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
      final task = ImagesDownloadTask.fromJson({
        'type': 'ImagesDownloadTask',
        'source': sourceKey,
        'comicId': 'comic-1',
        'comic': {
          'title': 'Test Comic',
          'subtitle': '',
          'cover': 'cover.png',
          'description': '',
          'tags': <String, List<String>>{},
          'chapters': null,
          'sourceKey': sourceKey,
          'comicId': 'comic-1',
        },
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

class _QueuedTask extends DownloadTask {
  int resumes = 0;
  bool _paused = true;
  @override
  bool get isPaused => _paused;
  @override
  bool get isError => false;
  @override
  double get progress => 0;
  @override
  int get speed => 0;
  @override
  String get title => 'Next comic';
  @override
  String? get cover => null;
  @override
  String get message => '';
  @override
  String get id => 'next';
  @override
  ComicType get comicType => ComicType.local;
  @override
  void resume() {
    resumes++;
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
  _CompletedTask(this._taskId);

  final String _taskId;

  @override
  String get id => _taskId;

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
