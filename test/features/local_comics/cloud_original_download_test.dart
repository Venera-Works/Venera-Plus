import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as archive;
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/painting.dart' show ImageChunkEvent;
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, StandardMethodCodec;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart' show PdfOutlineNode;
import 'package:venera_plus/app_runtime/android_downloads.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/foundation/missing_download_page.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

const _deadline = Duration(seconds: 10);
const _workName = '云端原件 漫画 %';
const _fileName = '原始画集 第01册.cbz';
const _originalId = '/library/$_workName/$_fileName';
const _library = RemoteLibrary(
  id: 'original-download-library',
  sourceKey: 'original-download-source',
  accountId: 'original-download-account',
  directories: ['/library/'],
  name: '原件下载验收库',
  autoRefresh: false,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late _LoopbackArchiveStore cloud;
  late RemoteLibraryEngine engine;
  late ComicSource source;
  late LocalManager manager;

  Future<void> openRuntime() async {
    engine = RemoteLibraryEngine(library: _library, store: cloud);
    RemoteLibraryEngines.replace(engine);
    source = engine.create();
    ComicSourceManager().add(source);
    manager = LocalManager();
    LocalManager.debugSkipComicSourceInit = true;
    await manager.init();
  }

  Future<void> closeRuntime() async {
    final tasks = manager.downloadingTasks.toList();
    for (final task in tasks.where((task) => !task.isPaused)) {
      task.pause();
    }
    await Future.wait(
      tasks.map((task) => task.pendingCleanup),
    ).timeout(_deadline);
    await manager.pendingDownloadTaskWrites.timeout(_deadline);
    LocalManager.resetForTesting();
    ComicSourceManager().remove(_library.sourceKey);
    await RemoteLibraryEngines.cancelAll();
    await RemoteLibrarySource.resetCacheForTesting();
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('cloud-original-test-');
    addTearDown(() => root.delete(recursive: true));
    App.dataPath = App.cachePath = root.path;
    CacheManager.debugDisableInitialScan = true;
    addTearDown(CacheManager.resetForTesting);
    final library = await Directory(p.join(root.path, 'comics')).create();
    await File(p.join(root.path, 'local_path')).writeAsString(library.path);
    cloud = await _LoopbackArchiveStore.start();
    addTearDown(cloud.close);
    RemoteLibrarySource.archiveDioFactory = () => Dio()
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
      );
    RemoteLibrarySource.archiveSchedulerFactory = () =>
        RemoteReadScheduler(minInterval: Duration.zero);
    addTearDown(() {
      RemoteLibrarySource.archiveDioFactory = null;
      RemoteLibrarySource.archiveSchedulerFactory = null;
    });
    addTearDown(closeRuntime);
    await openRuntime();
  });

  CloudOriginalDownloadTask enqueue(
    String id, {
    ComicDetails? comic,
    List<String>? chapters,
  }) {
    final task = createComicDownloadTask(
      source: source,
      comicId: id,
      comic: comic,
      comicTitle: '书架展示标题',
      chapters: chapters,
    );
    expect(task, isA<CloudOriginalDownloadTask>());
    manager.addTask(task);
    return task as CloudOriginalDownloadTask;
  }

  LocalComic shelved(DownloadTask task) {
    final comic = manager.find(task.id, task.comicType);
    expect(comic, isNotNull, reason: '书架应登记已写入的可读原件');
    return comic!;
  }

  Future<void> expectFinished(
    DownloadTask task, {
    List<DownloadTask> remaining = const [],
  }) async {
    await task.pendingCleanup.timeout(_deadline);
    await manager.pendingDownloadTaskWrites.timeout(_deadline);
    expect(task.isError, isFalse, reason: task.message);
    expect(task.progress, 1);
    expect(manager.downloadingTasks, remaining);
    expect(shelved(task).isIncomplete, isFalse);
  }

  Future<({CloudOriginalDownloadTask task, List<_ByteRange> saved})>
  interruptAndRestart(_ZipFixture book) async {
    cloud.files[_originalId] = book;
    final pageRequest = cloud.holdAt(book.secondPageOffset);
    final original = enqueue(_originalId);
    final stopped = original.pendingCleanup;
    final request = await Future.any([
      pageRequest,
      stopped.then((_) => fail('请求远处页面前任务已停止：${original.message}')),
    ]).timeout(_deadline);

    final shelf = shelved(original);
    expect(shelf.isIncomplete, isTrue);
    expect(shelf.directory, _workName);
    expect(shelf.originalFile!.existsSync(), isFalse);
    expect(request.range!.start, lessThanOrEqualTo(book.secondPageOffset));
    expect(request.bytesSent, 0);
    final bytesRequested = cloud.requests.fold(
      0,
      (total, request) => total + (request.range?.length ?? 0),
    );
    expect(bytesRequested, lessThan(book.bytes.length));

    final delivered = cloud.requests.where((request) => request.bytesSent > 0);
    expect(
      delivered.take(book.inspectionReads.length).map((r) => r.range),
      book.inspectionReads,
    );
    final saved = [
      for (final request in delivered.skip(book.inspectionReads.length))
        request.range!,
    ];
    expect(saved, isNotEmpty);
    final savedBytes = saved.fold(0, (total, range) => total + range.length);
    expect(original.progress, closeTo(savedBytes / book.bytes.length, 1e-9));

    final retrying = Completer<void>();
    void onTaskChanged() {
      if (original.isWaitingToRetry && !retrying.isCompleted) {
        retrying.complete();
      }
    }

    original.addListener(onTaskChanged);
    try {
      cloud.disconnect();
      await Future.any([
        retrying.future,
        stopped.then((_) => fail('连接断开后任务未等待重试：${original.message}')),
      ]).timeout(_deadline);
    } finally {
      original.removeListener(onTaskChanged);
    }
    await closeRuntime();

    final httpCount = cloud.requests.length;
    final storeCount = cloud.operations;
    await openRuntime();
    final restored =
        manager.downloadingTasks.single as CloudOriginalDownloadTask;
    expect(restored, isNot(same(original)));
    expect(restored.id, original.id);
    expect(restored.comicType, original.comicType);
    expect(restored.isPaused, isTrue);
    expect(restored.isPausedByUser, isFalse);
    expect(restored.progress, original.progress);

    final reopened = shelved(restored);
    expect(reopened.createdAt, shelf.createdAt);
    expect(reopened.isIncomplete, isTrue);
    final pages = await manager.getImages(reopened.id, reopened.comicType, 1);
    expect(pages, hasLength(book.pages.length));
    expect(
      await ImageDownloader.readLocalComicImage(pages.first),
      book.pages.first,
    );
    final chapter = reopened.chapters?.ids.single ?? '';
    final chunks = StreamController<ImageChunkEvent>.broadcast();
    addTearDown(chunks.close);
    for (final position in [1, 2]) {
      expect(
        pages[position],
        '$missingCloudOriginalPagePrefix${Uri.encodeComponent(reopened.id)}/'
        '${Uri.encodeComponent(chapter)}/$position',
      );
      await expectLater(
        ReaderImageProvider(
          pages[position],
          source.key,
          reopened.id,
          chapter,
          position + 1,
        ).load(chunks, () {}),
        throwsA(isA<MissingDownloadPage>()),
      );
    }
    expect(cloud.requests, hasLength(httpCount));
    expect(cloud.operations, storeCount);
    return (task: restored, saved: saved);
  }

  Future<List<_Request>> reconnectAndFinish(DownloadTask task) async {
    final firstRequest = cloud.requests.length;
    cloud.connected = true;
    await manager.resumeTask(task);
    await expectFinished(task);
    return cloud.requests.sublist(firstRequest);
  }

  Future<void> expectPages(
    LocalComic comic,
    Object chapter,
    _ZipFixture book,
  ) async {
    final keys = await manager.getImages(comic.id, comic.comicType, chapter);
    final pages = await Future.wait(
      keys.map(ImageDownloader.readLocalComicImage),
    );
    expect(pages, book.pages);
  }

  for (final mode in ['续传', '顺序', '取消', '页数不符']) {
    test('PDF 原件补齐后切换索引，不批量渲染临时页（$mode）', () async {
      const id = '/library/画册/原件.pdf';
      const count = 249;
      final bytes = Uint8List(3 * 1024 * 1024)
        ..fillRange(0, 3 * 1024 * 1024, 37);
      cloud.files[id] = _ZipFixture(
        bytes,
        const [],
        DateTime.utc(2026, 10, 20),
        const [],
        0,
      );
      cloud.sendValidator = mode != '顺序';
      final rendered = <int>[];
      final inspecting = Completer<void>();
      final release = Completer<void>();
      final preview = image.encodeJpg(image.Image(width: 8, height: 8));
      late CloudOriginalDownloadTask task;
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        RemotePdfReader.debugOpenDocument = null;
      });
      RemotePdfReader.debugOpenDocument =
          ({
            required read,
            required size,
            required sourceName,
            cancelToken,
          }) async {
            await read(0, 4096);
            final check = task.isFinalizing && task.progress == 1;
            if (check) {
              if (!inspecting.isCompleted) inspecting.complete();
              await release.future;
            }
            return _DownloadPdf(check && mode == '页数不符' ? count - 1 : count, (
              page,
            ) async {
              rendered.add(page);
              if (page == 3) throw const RemotePdfFullDownloadRequired();
              await read(page * 8192, 4096);
              return preview;
            });
          };
      task = enqueue(id);
      final stopped = task.pendingCleanup;
      await Future.any([
        inspecting.future,
        stopped.then((_) {
          if (!inspecting.isCompleted) fail('原件未校验便已结束：${task.message}');
        }),
      ]).timeout(_deadline);
      expect(task.isFinalizing, isTrue);
      expect(task.progress, 1);
      expect(rendered, [1, 2, 3]);
      final before = shelved(task);
      expect(before.isIncomplete, isTrue);
      expect(before.originalFile!.existsSync(), isFalse);
      final oldPath = before.cloudOriginal!.chapters.values.single.indexPath!;
      final old = await CloudOriginalLocalIndex.load(oldPath);
      expect(old.availablePages, {'pdf:1', 'pdf:2'});
      final images = old.pdfImages.values.map(cloudOriginalDataFile).toList();
      expect(images, hasLength(2));
      expect(images.every((file) => file.existsSync()), isTrue);
      final keys = await manager.getImages(before.id, before.comicType, 1);
      expect(keys, hasLength(count));
      expect(await ImageDownloader.readLocalComicImage(keys.first), preview);
      expect(keys.last, startsWith(missingCloudOriginalPagePrefix));
      if (mode == '取消') task.cancel();
      release.complete();
      await task.pendingCleanup.timeout(_deadline);
      expect(rendered, [1, 2, 3], reason: '整件校验后不应逐页渲染');
      final after = shelved(task);
      final chapter = after.cloudOriginal!.chapters.values.single;
      if (mode == '取消' || mode == '页数不符') {
        expect(task.isError, mode == '页数不符', reason: task.message);
        expect(after.isIncomplete, isTrue);
        expect(chapter.indexPath, oldPath);
        expect(after.originalFile!.existsSync(), isFalse);
        expect(await ImageDownloader.readLocalComicImage(keys.first), preview);
        return;
      }
      await expectFinished(task);
      expect(await after.originalFile!.readAsBytes(), bytes);
      expect(chapter.complete, isTrue);
      expect(chapter.pageCount, count);
      expect(chapter.indexPath, isNot(oldPath));
      final current = await CloudOriginalLocalIndex.load(chapter.indexPath!);
      expect(current.availablePages, hasLength(count));
      expect(current.pdfImages, isEmpty);
      expect(images.any((file) => file.existsSync()), isFalse);
      expect(cloudOriginalDataFile(oldPath).existsSync(), isFalse);
      final stage = cloudOriginalDataFile(chapter.indexPath!).parent;
      expect(
        stage.listSync().whereType<File>().map((f) => p.basename(f.path)),
        [p.posix.basename(chapter.indexPath!)],
      );
      final complete = await manager.getImages(after.id, after.comicType, 1);
      expect(complete, hasLength(count));
      expect(
        complete.where((key) => key.startsWith(missingCloudOriginalPagePrefix)),
        isEmpty,
      );
      expect(await ImageDownloader.readLocalComicImage(complete.last), preview);
      expect(rendered.last, count);
    });
  }

  for (final canResume in [true, false]) {
    test(
      '重建任务采用新分章，发布回执恢复补齐短读并接续在途旧索引（${canResume ? '同代续传' : '顺序换代'}）',
      () async {
        const id = '/library/重建/画册.pdf';
        const metadata = '$id.metadata.json';
        cloud.sendValidator = canResume;
        final bytes = Uint8List(3 * 1024 * 1024);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = i % 251;
        }
        cloud.files[id] = _originalFixture(bytes);
        void chapters(int split) {
          cloud.files[metadata] = _originalFixture(
            utf8.encode(
              jsonEncode({
                'title': '画册',
                'author': '',
                'tags': [],
                'chapters': [
                  {'title': '前篇 $split', 'start': 1, 'end': split},
                  {'title': '后篇 $split', 'start': split + 1, 'end': 6},
                ],
              }),
            ),
            revision: split,
          );
        }

        chapters(2);
        final pages = List.generate(6, (i) {
          final page = image.Image(width: 8 + i, height: 8);
          return image.encodeJpg(page);
        });
        var firstRun = true;
        addTearDown(() => RemotePdfReader.debugOpenDocument = null);
        RemotePdfReader.debugOpenDocument =
            ({
              required read,
              required size,
              required sourceName,
              cancelToken,
            }) async {
              // 用非零偏移和非恒定字节验证短读后的拼接内容。
              expect(
                await read(17, 4096),
                Uint8List.sublistView(bytes, 17, 4113),
              );
              return _DownloadPdf(6, (page) async {
                if (firstRun && page == 3) throw StateError('中断第三页以保留上一代预览');
                await read(page * 8192, 4096);
                return pages[page - 1];
              });
            };
        final first = enqueue(id);
        await first.pendingCleanup.timeout(_deadline);
        expect(first.isError, isTrue);
        expect(first.message, contains('中断第三页'));
        final before = shelved(first);
        final chapterId = before.chapters!.ids.first;
        final oldPath = before.cloudOriginal!.chapters[chapterId]!.indexPath!;
        final previous = await CloudOriginalLocalIndex.load(oldPath);
        expect(previous.pages[chapterId], ['pdf:1', 'pdf:2']);
        final preview = cloudOriginalDataFile(previous.pdfImages['pdf:1']!);
        expect(await preview.readAsBytes(), pages.first);
        first.cancel();
        await first.pendingCleanup.timeout(_deadline);
        expect(manager.downloadingTasks, isEmpty);
        expect(preview.existsSync(), isTrue);

        // 只改旁车。可续传时复用原件检查点，无校验器时必须另起一代。
        await closeRuntime();
        chapters(3);
        firstRun = false;
        await openRuntime();
        final failure = _FailCompleteIndex();
        final second = IOOverrides.runWithIOOverrides(
          () => enqueue(id),
          failure,
        );
        await second.pendingCleanup.timeout(_deadline);
        expect(second, isNot(same(first)));
        expect(second.isError, isTrue, reason: second.message);
        expect(second.message, contains('模拟完整索引写入失败'));
        final interrupted = shelved(second);
        final original = interrupted.originalFile!;
        expect(await original.readAsBytes(), bytes);
        final oldStage = p.posix.dirname(oldPath);
        final candidates = List<String>.from(second.toJson()['stages'] as List);
        final published = candidates.singleWhere(
          (stage) => cloudOriginalDataFile(
            '${p.posix.dirname(stage)}/published.json',
          ).existsSync(),
        );
        final receipt = cloudOriginalDataFile(
          '${p.posix.dirname(published)}/published.json',
        );
        expect(jsonDecode(await receipt.readAsString())['stage'], published);
        expect(published == oldStage, canResume);
        expect(
          cloudOriginalDataFile('$oldStage/original.part').existsSync(),
          isTrue,
        );
        expect(interrupted.isIncomplete, isTrue);
        expect(
          interrupted.cloudOriginal!.chapters[chapterId]!.indexPath,
          oldPath,
        );
        final oldKeys = await manager.getImages(
          id,
          second.comicType,
          chapterId,
        );
        expect(oldKeys, hasLength(2));
        expect(
          await ImageDownloader.readLocalComicImage(oldKeys.first),
          pages.first,
        );
        expect(preview.existsSync(), isTrue);

        await closeRuntime();
        await openRuntime();
        final restored =
            manager.downloadingTasks.single as CloudOriginalDownloadTask;
        expect(restored, isNot(same(second)));
        final delayed = _HoldIndexStat(cloudOriginalDataFile(oldPath).path);
        final inFlight = IOOverrides.runWithIOOverrides(
          () => manager.getImages(id, restored.comicType, chapterId),
          delayed,
        );
        try {
          await delayed.started.future.timeout(_deadline);
          expect(preview.existsSync(), isTrue);
          final requests = cloud.requests.length;
          final short = _ShortOriginalReads(original.path);
          await IOOverrides.runWithIOOverrides(() async {
            await manager.resumeTask(restored);
            await expectFinished(restored);
          }, short);
          expect(short.continuations, greaterThan(1));
          expect(short.opened, greaterThan(0));
          expect(short.closed, short.opened);
          expect(cloud.requests.length, requests, reason: '回执已存在，不应重取原件或旁车');
          expect(cloudOriginalDataFile(oldPath).existsSync(), isFalse);
          expect(preview.existsSync(), isFalse);
          expect(
            cloudOriginalDataFile('$oldStage/original.part').existsSync(),
            isFalse,
          );
          if (!canResume) {
            expect(cloudOriginalDataFile(oldPath).parent.existsSync(), isFalse);
          }
        } finally {
          delayed.release.complete();
        }
        final current = shelved(restored);
        expect(current.createdAt, before.createdAt);
        expect(current.chapters!.allChapters.values, ['前篇 3', '后篇 3']);
        final ids = current.chapters!.ids.toList();
        expect(ids.first, chapterId);
        final index = await CloudOriginalLocalIndex.load(
          current.cloudOriginal!.chapters[chapterId]!.indexPath!,
        );
        expect(index.pages, {
          ids.first: ['pdf:1', 'pdf:2', 'pdf:3'],
          ids.last: ['pdf:4', 'pdf:5', 'pdf:6'],
        });
        final resumed = await inFlight.timeout(_deadline);
        expect(
          resumed,
          await manager.getImages(id, current.comicType, ids.first),
        );
        expect(resumed, hasLength(3));
        expect(
          await ImageDownloader.readLocalComicImage(resumed.last),
          pages[2],
        );
        final last = await manager.getImages(id, current.comicType, ids.last);
        expect(await ImageDownloader.readLocalComicImage(last.first), pages[3]);
        expect(await original.readAsBytes(), bytes);
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );
  }

  test('多卷恢复处理已发布首卷时保留无预览的后卷完整断点', () async {
    const directory = '/library/多卷画册/';
    const first = '$directory卷 01.pdf';
    const second = '$directory卷 02.pdf';
    final id = RemoteComicWork(
      directory: directory,
      title: '多卷画册',
      volumes: const [],
    ).id;
    final a = Uint8List(512 * 1024)..fillRange(0, 512 * 1024, 41);
    final b = Uint8List(768 * 1024)..fillRange(0, 768 * 1024, 42);
    cloud.files[first] = _originalFixture(a);
    cloud.files[second] = _originalFixture(b);
    final preview = image.encodeJpg(image.Image(width: 8, height: 8));
    late CloudOriginalDownloadTask task;
    var failFinalCheck = true;
    addTearDown(() => RemotePdfReader.debugOpenDocument = null);
    RemotePdfReader.debugOpenDocument =
        ({
          required read,
          required size,
          required sourceName,
          cancelToken,
        }) async {
          final header = await read(0, 4096);
          expect(header, everyElement(size == a.length ? 41 : 42));
          if (sourceName == second && task.isFinalizing && failFinalCheck) {
            throw StateError('第二卷已收齐，校验中断');
          }
          return _DownloadPdf(2, (page) async {
            if (sourceName == second) {
              throw const RemotePdfFullDownloadRequired();
            }
            return preview;
          });
        };
    task = enqueue(id, chapters: [first, second]);
    await task.pendingCleanup.timeout(_deadline);
    expect(task.isError, isTrue);
    expect(task.message, contains('第二卷已收齐'), reason: task.message);
    final shelf = shelved(task);
    expect(shelf.downloadedChapters, [first]);
    expect(shelf.hasReadableChapter(second), isFalse);
    expect(await shelf.volumeFile(first)!.readAsBytes(), a);
    final stages = List<String>.from(task.toJson()['stages'] as List);
    final pending = stages.singleWhere(
      (stage) => cloudOriginalDataFile('$stage/original.part').existsSync(),
    );
    final part = cloudOriginalDataFile('$pending/original.part');
    final ranges = cloudOriginalDataFile('$pending/ranges.json');
    expect(await part.readAsBytes(), b);
    expect(jsonDecode(await ranges.readAsString()), [
      [0, b.length],
    ]);
    await closeRuntime();
    await openRuntime();
    failFinalCheck = false;
    final resumed =
        manager.downloadingTasks.single as CloudOriginalDownloadTask;
    expect(resumed, isNot(same(task)));
    task = resumed;
    final start = cloud.requests.length;
    await manager.resumeTask(task);
    await expectFinished(task);
    final verified = cloud.requests.skip(start).toList();
    expect(verified, isNotEmpty, reason: '必须复核第二卷的来源版本');
    expect(verified.map((request) => request.path).toSet(), {second});
    expect(
      verified.map((request) => request.range!.length),
      everyElement(lessThanOrEqualTo(4096)),
      reason: '已收齐的后卷只能做版本复核，不能重新下载正文',
    );
    final complete = shelved(task);
    expect(complete.downloadedChapters, unorderedEquals([first, second]));
    expect(await complete.volumeFile(first)!.readAsBytes(), a);
    expect(await complete.volumeFile(second)!.readAsBytes(), b);
    expect(part.existsSync(), isFalse);
    expect(ranges.existsSync(), isFalse);
  });

  test('云端原件在下载页暂停后重启，仍可下载下一部作品', () async {
    final book = cloud.files[_originalId] = await _ZipFixture.create(
      1,
      separatePages: true,
    );
    final reached = cloud.holdAt(book.secondPageOffset);
    final first = enqueue(_originalId);
    await reached.timeout(_deadline);
    await manager.pauseTask(first);
    cloud.disconnect();
    await first.pendingCleanup.timeout(_deadline);
    await closeRuntime();

    cloud.connected = true;
    await openRuntime();
    final paused = manager.downloadingTasks.single;
    expect(paused, isA<CloudOriginalDownloadTask>());
    expect(paused.isPausedByUser, isTrue);
    final firstRequests = cloud.requests
        .where((request) => request.path == first.id)
        .length;
    const nextId = '/library/下一部作品/下一卷.cbz';
    final nextBook = cloud.files[nextId] = await _ZipFixture.create(2);
    final second = enqueue(nextId);
    expect(manager.activeDownloadTask, same(second));
    await expectFinished(second, remaining: [paused]);
    expect(paused.isPaused, isTrue);
    expect(
      cloud.requests.where((request) => request.path == first.id),
      hasLength(firstRequests),
    );
    expect(await shelved(second).originalFile!.readAsBytes(), nextBook.bytes);
  });

  test('云端原件最终失败后下一部正常入库，取得原件后可显式重试', () async {
    final first = enqueue(_originalId);
    await first.pendingCleanup.timeout(_deadline);
    expect(first.isError, isTrue);
    final error = first.message;
    const nextId = '/library/下一部作品/下一卷.cbz';
    final nextBook = cloud.files[nextId] = await _ZipFixture.create(2);
    final second = enqueue(nextId);
    expect(manager.activeDownloadTask, same(second));
    await expectFinished(second, remaining: [first]);
    expect(first.isError, isTrue);
    expect(first.message, error);
    expect(manager.currentDownloadTask, same(first));
    expect(await shelved(second).originalFile!.readAsBytes(), nextBook.bytes);

    await closeRuntime();
    await openRuntime();
    final failed = manager.downloadingTasks.single;
    expect(failed.isError, isTrue);
    expect(failed.message, error);
    cloud.files[_originalId] = await _ZipFixture.create(1);
    await manager.resumeTask(failed);
    await expectFinished(failed);
  });

  test('原件退避后自动推进，通知暂停后等 B 落盘结束才重试 A', () async {
    const nextId = '/library/等待接续/第二卷.cbz';
    cloud.files[_originalId] = await _ZipFixture.create(1);
    cloud.files[nextId] = await _ZipFixture.create(2);
    final firstRequest = Completer<void>();
    final allowDisconnect = Completer<void>();
    final waiting = Completer<void>();
    final directories = <String>[];
    var attempts = 0;
    cloud.beforeList = (directory) async {
      directories.add(directory);
      if (directory != '/library/$_workName/') return;
      attempts++;
      if (attempts == 1) {
        firstRequest.complete();
        await allowDisconnect.future;
        throw const SocketException('模拟原件列表断网');
      }
      if (attempts == 2) throw StateError('模拟原件列表最终失败');
    };
    final heldWrite = _HeldCoverWrite();
    addTearDown(() {
      if (!allowDisconnect.isCompleted) allowDisconnect.complete();
      if (!heldWrite.release.isCompleted) heldWrite.release.complete();
      cloud.beforeList = null;
    });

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

    await IOOverrides.runWithIOOverrides(() async {
      final first = enqueue(_originalId);
      void onWaiting() {
        if (first.isWaitingToRetry && !waiting.isCompleted) waiting.complete();
      }

      first.addListener(onWaiting);
      addTearDown(() => first.removeListener(onWaiting));
      await firstRequest.future.timeout(_deadline);
      final second = enqueue(nextId);
      expect(second.isPaused, isTrue);
      allowDisconnect.complete();
      await waiting.future.timeout(_deadline);
      expect(manager.activeDownloadTask, same(first));
      expect(second.isPaused, isTrue);
      expect(directories, ['/library/$_workName/']);
      first.retryNow();

      await heldWrite.started.future.timeout(_deadline);
      expect(first.isError, isTrue);
      expect(manager.activeDownloadTask, same(second));
      expect(directories, [
        '/library/$_workName/',
        '/library/$_workName/',
        '/library/等待接续/',
      ]);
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
      await delivered.future.timeout(_deadline);
      expect(second.isPausedByUser, isTrue);
      expect(first.isPausedByUser, isFalse);
      expect(first.isError, isTrue);
      final stopped = second.pendingCleanup;
      var secondSettled = false;
      unawaited(stopped.then((_) => secondSettled = true));
      await manager.resumeTask(first);
      await pumpEventQueue();
      expect(secondSettled, isFalse);
      expect(attempts, 2, reason: 'B 的本地写入尚未结算');

      heldWrite.release.complete();
      await stopped.timeout(_deadline);
      await expectFinished(first, remaining: [second]);
      expect(attempts, 3);
      expect(second.isPausedByUser, isTrue);
    }, heldWrite);
  });

  test('在线读图后原件下载和暂停续传只复核版本，不重复传输同版 ZIP 正文', () async {
    final book = cloud.files[_originalId] = await _ZipFixture.create(
      1,
      separatePages: true,
    );
    final pages = await engine.loadComicPages(_originalId, null);
    expect(pages.success, isTrue, reason: pages.errorMessage);
    final close = engine.beginArchiveReading(_originalId);
    try {
      final config = await engine.getImageLoadingConfig(
        pages.data.first,
        _originalId,
        '',
      );
      final load =
          config['loadBytes'] as Future<Uint8List> Function(CancelToken);
      expect(await load(CancelToken()).timeout(_deadline), book.pages.first);
      // 首页交付时后台响应可能仍在写后续块，等整件落盘再离开阅读器。
      final timer = Stopwatch()..start();
      while (CacheManager().currentSize < book.bytes.length &&
          timer.elapsed < _deadline) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        CacheManager().currentSize,
        greaterThanOrEqualTo(book.bytes.length),
      );
    } finally {
      close();
    }

    final start = cloud.requests.length;
    final task = enqueue(_originalId);
    late Future<void> pause;
    void pauseOnceReadable() {
      if (manager.find(task.id, task.comicType)?.isIncomplete != true) return;
      task.removeListener(pauseOnceReadable);
      pause = manager.pauseTask(task);
    }

    task.addListener(pauseOnceReadable);
    await task.pendingCleanup.timeout(_deadline);
    expect(task.isPausedByUser, isTrue, reason: task.message);
    await pause.timeout(_deadline);
    expect(task.progress, greaterThan(0));
    expect(task.progress, lessThan(1));
    final partial = shelved(task);
    final keys = await manager.getImages(partial.id, partial.comicType, 1);
    expect(
      await ImageDownloader.readLocalComicImage(keys.first),
      book.pages.first,
    );
    expect(keys.last, startsWith(missingCloudOriginalPagePrefix));
    final initial = cloud.requests.sublist(start);
    _expectInspection(initial, book);
    expect(initial, hasLength(book.inspectionReads.length));

    final resumed = await reconnectAndFinish(task);
    _expectInspection(resumed, book);
    expect(resumed, hasLength(book.inspectionReads.length));
    expect(
      resumed.map((r) => r.ifUnmodifiedSince),
      everyElement(book.validator),
    );
    final complete = shelved(task);
    expect(await complete.originalFile!.readAsBytes(), book.bytes);
    await expectPages(complete, 1, book);
  });

  test('断网重启后书架保留原页序并且只补齐缺失的 ZIP 区段', () async {
    final book = await _ZipFixture.create(1, separatePages: true);
    final (:task, :saved) = await interruptAndRestart(book);
    final resumed = await reconnectAndFinish(task);
    expect(
      resumed.map((r) => r.ifUnmodifiedSince),
      everyElement(book.validator),
    );
    _expectInspection(resumed, book);
    _expectWholeTransfer(
      book,
      resumed.skip(book.inspectionReads.length),
      saved: saved,
    );

    final finished = shelved(task);
    expect(finished.directory, _workName);
    expect(finished.originalRelativePath, _fileName);
    expect(await finished.originalFile!.readAsBytes(), book.bytes);
    await expectPages(finished, 1, book);
  });

  test('仅 Last-Modified 变化时重取同名同长度 ZIP 并丢弃旧字节', () async {
    final previous = await _ZipFixture.create(1, separatePages: true);
    final next = await _ZipFixture.create(2, separatePages: true);
    expect(next.bytes, hasLength(previous.bytes.length));
    expect(next.pages.first, isNot(previous.pages.first));
    final (:task, saved: _) = await interruptAndRestart(previous);
    final shelf = shelved(task);

    cloud.files[_originalId] = next;
    final resumed = await reconnectAndFinish(task);
    expect(resumed.first.ifUnmodifiedSince, previous.validator);
    expect(resumed.first.status, HttpStatus.preconditionFailed);
    expect(resumed.first.bytesSent, 0);
    final newVersion = resumed.skip(1).toList();
    _expectInspection(newVersion, next);
    expect(newVersion.first.ifUnmodifiedSince, isNull);
    expect(
      newVersion.skip(1).map((r) => r.ifUnmodifiedSince),
      everyElement(next.validator),
    );
    _expectWholeTransfer(next, newVersion.skip(next.inspectionReads.length));

    final finished = shelved(task);
    expect(finished.id, shelf.id);
    expect(finished.createdAt, shelf.createdAt);
    expect(finished.baseDir, shelf.baseDir);
    expect(await finished.originalFile!.readAsBytes(), next.bytes);
    await expectPages(finished, 1, next);
  });

  test('先取第二卷再补第一卷时保留作品和卷的来源身份', () async {
    const first = '/library/$_workName/卷 01.cbz';
    const second = '/library/$_workName/卷 02.cbz';
    final firstBook = cloud.files[first] = await _ZipFixture.create(1);
    final secondBook = cloud.files[second] = await _ZipFixture.create(2);
    final sync = await engine.synchronize();
    expect(sync.success, isTrue, reason: sync.errorMessage);
    await engine.waitForBackgroundTasks();
    final listing = await source.explorePages.single.loadPage!(1);
    final id = listing.data.single.id;
    final details = await source.loadComicInfo!(id);
    expect(details.success, isTrue, reason: details.errorMessage);
    expect(details.data.chapters!.ids, [first, second]);

    var firstRequest = cloud.requests.length;
    final one = enqueue(id, comic: details.data, chapters: [second]);
    await expectFinished(one);
    expect(cloud.requests.skip(firstRequest).map((r) => r.path).toSet(), {
      second,
    });
    final selected = shelved(one);
    expect(selected.id, id);
    expect(selected.sourceKey, source.key);
    expect(selected.isVolumeWork, isTrue);
    expect(selected.directory, _workName);
    expect(selected.chapters!.ids, [first, second]);
    expect(selected.downloadedChapters, [second]);
    expect(selected.hasReadableChapter(first), isFalse);
    expect(await selected.volumeFile(second)!.readAsBytes(), secondBook.bytes);
    expect(
      File(p.join(selected.baseDir, p.posix.basename(first))).existsSync(),
      isFalse,
    );
    await expectPages(selected, second, secondBook);

    await closeRuntime();
    await openRuntime();
    firstRequest = cloud.requests.length;
    final rest = enqueue(id, comic: details.data, chapters: [first]);
    await expectFinished(rest);
    expect(cloud.requests.skip(firstRequest).map((r) => r.path).toSet(), {
      first,
    });
    final combined = manager.getRecent().single;
    expect(combined.id, selected.id);
    expect(combined.comicType, selected.comicType);
    expect(combined.createdAt, selected.createdAt);
    expect(combined.baseDir, selected.baseDir);
    expect(combined.chapters!.ids, [first, second]);
    expect(combined.downloadedChapters, unorderedEquals([first, second]));
    expect(await combined.volumeFile(first)!.readAsBytes(), firstBook.bytes);
    expect(await combined.volumeFile(second)!.readAsBytes(), secondBook.bytes);
    await expectPages(combined, first, firstBook);
    await expectPages(combined, second, secondBook);
  });
}

typedef _ByteRange = ({int start, int end});

extension on _ByteRange {
  int get length => end - start;
}

void _expectInspection(List<_Request> requests, _ZipFixture book) {
  expect(
    requests.take(book.inspectionReads.length).map((request) => request.range),
    book.inspectionReads,
  );
  expect(requests.map((request) => request.ifMatch), everyElement(isNull));
}

void _expectWholeTransfer(
  _ZipFixture book,
  Iterable<_Request> body, {
  List<_ByteRange> saved = const [],
}) {
  expect(body, isNotEmpty);
  for (final request in body) {
    expect(request.status, HttpStatus.partialContent);
    expect(request.bytesSent, request.range!.length);
  }
  final ranges = [...saved, for (final request in body) request.range!]
    ..sort((a, b) => a.start.compareTo(b.start));
  var offset = 0;
  for (final range in ranges) {
    expect(range.start, offset, reason: '原件传输区段不能重叠或留空：$ranges');
    offset = range.end;
  }
  expect(offset, book.bytes.length);
}

class _ZipFixture {
  _ZipFixture(
    this.bytes,
    this.pages,
    this.modifiedAt,
    this.inspectionReads,
    this.secondPageOffset,
  );

  final Uint8List bytes;
  final List<Uint8List> pages;
  final DateTime modifiedAt;
  final List<_ByteRange> inspectionReads;
  final int secondPageOffset;

  String get validator => HttpDate.format(modifiedAt);

  static Future<_ZipFixture> create(
    int revision, {
    bool separatePages = false,
  }) async {
    final modifiedAt = DateTime.utc(2026, 10, 20, 12, 0, revision);
    final zip = archive.Archive();
    final pages = <Uint8List>[];
    void add(String name, Uint8List bytes) => zip.addFile(
      archive.ArchiveFile.noCompress(name, bytes.length, bytes)
        ..lastModTime = modifiedAt.millisecondsSinceEpoch ~/ 1000,
    );

    for (final page in [2, 10, 20]) {
      final pixel = image.Image(width: 1, height: 1)
        ..setPixelRgb(0, 0, page, revision, 255);
      final bytes = image.encodePng(pixel, level: 0);
      pages.add(bytes);
      add('$page.png', bytes);
      if (separatePages && page != 20) {
        // 将缺页放在 ZIP 尾部索引窗口和首页预取范围之外。
        const size = 3 * 1024 * 1024;
        add('padding-$page.bin', Uint8List(size)..fillRange(0, size, revision));
      }
    }
    final bytes = archive.ZipEncoder().encodeBytes(zip);
    final inspectionReads = <_ByteRange>[(start: 0, end: 1)];
    final index = await RemoteZipIndex.read(
      fileSize: bytes.length,
      read: (start, length) async {
        inspectionReads.add((start: start, end: start + length));
        return Uint8List.sublistView(bytes, start, start + length);
      },
    );
    final second = index.entries.singleWhere((entry) => entry.name == '10.png');
    return _ZipFixture(
      bytes,
      pages,
      modifiedAt,
      inspectionReads,
      second.localHeaderOffset,
    );
  }
}

class _Request {
  _Request(this.path, this.range, this.ifMatch, this.ifUnmodifiedSince);

  final String path;
  final _ByteRange? range;
  final String? ifMatch;
  final String? ifUnmodifiedSince;
  int? status;
  var bytesSent = 0;
}

final class _HeldCoverWrite extends IOOverrides {
  final started = Completer<void>();
  final release = Completer<void>();
  bool _held = false;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!_held &&
        p.split(path).contains('cloud-original-downloads') &&
        p.basename(path).startsWith('cover.')) {
      _held = true;
      return _HeldCoverFile(file, this);
    }
    return file;
  }
}

class _HeldCoverFile extends Fake implements File {
  _HeldCoverFile(this.file, this.gate);

  final File file;
  final _HeldCoverWrite gate;

  @override
  String get path => file.path;

  @override
  Directory get parent => file.parent;

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    gate.started.complete();
    await gate.release.future;
    return file.writeAsBytes(bytes, mode: mode, flush: flush);
  }
}

class _LoopbackArchiveStore extends Fake implements RemoteFileStore {
  _LoopbackArchiveStore(this.server);

  final HttpServer server;
  final files = <String, _ZipFixture>{};
  final requests = <_Request>[];
  final _rangeHeader = RegExp(r'^bytes=(\d+)-(\d+)$');
  var operations = 0;
  Future<void> Function(String directory)? beforeList;
  var connected = true;
  var sendValidator = true;
  int? _gateOffset;
  Completer<_Request>? _heldRequest;
  Completer<void>? _releaseRequest;

  static Future<_LoopbackArchiveStore> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final store = _LoopbackArchiveStore(server);
    server.listen(store._serve);
    return store;
  }

  Future<_Request> holdAt(int offset) {
    _gateOffset = offset;
    _releaseRequest = Completer<void>();
    return (_heldRequest = Completer<_Request>()).future;
  }

  void disconnect() {
    connected = false;
    _gateOffset = null;
    _releaseRequest?.complete();
    _releaseRequest = null;
  }

  Future<void> close() async {
    disconnect();
    await server.close(force: true);
  }

  Future<void> _serve(HttpRequest incoming) async {
    final path = incoming.uri.queryParameters['path']!;
    final match = _rangeHeader.firstMatch(
      incoming.headers.value(HttpHeaders.rangeHeader) ?? '',
    );
    final range = match == null
        ? null
        : (
            start: int.parse(match.group(1)!),
            end: int.parse(match.group(2)!) + 1,
          );
    final request = _Request(
      path,
      range,
      incoming.headers.value(HttpHeaders.ifMatchHeader),
      incoming.headers.value(HttpHeaders.ifUnmodifiedSinceHeader),
    );
    requests.add(request);
    final response = incoming.response;
    try {
      final gateOffset = _gateOffset;
      if (connected &&
          range != null &&
          gateOffset != null &&
          range.start <= gateOffset &&
          gateOffset < range.end) {
        _gateOffset = null;
        _heldRequest!.complete(request);
        await _releaseRequest!.future;
      }
      if (!connected) {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      final file = files[path]!;
      final ifUnmodified = request.ifUnmodifiedSince;
      if (sendValidator) {
        response.headers.set(HttpHeaders.lastModifiedHeader, file.validator);
      }
      if (request.ifMatch != null ||
          ifUnmodified != null &&
              file.modifiedAt.isAfter(HttpDate.parse(ifUnmodified))) {
        response.statusCode = HttpStatus.preconditionFailed;
      } else if (range == null ||
          range.start >= range.end ||
          range.end > file.bytes.length) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      } else {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${range.start}-${range.end - 1}/${file.bytes.length}',
        );
        response.contentLength = range.length;
        response.add(Uint8List.sublistView(file.bytes, range.start, range.end));
        request.bytesSent = range.length;
      }
      request.status = response.statusCode;
      await response.close();
    } on SocketException {
      // 测试结束时任务可能先取消正在发送的响应。
    } on HttpException {
      // 连接可以在等待下一段时被客户端关闭。
    }
  }

  @override
  final account = StorageAccount(
    id: _library.accountId,
    backend: StorageBackend.openlist,
    driver: 'GoogleDrive',
    name: '验收账号',
    authorization: {},
  );

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    operations++;
    await beforeList?.call(directory);
    final entries = <String, RemoteEntry>{};
    for (final file in files.entries.where(
      (entry) => entry.key.startsWith(directory),
    )) {
      final relative = file.key.substring(directory.length);
      final slash = relative.indexOf('/');
      if (slash < 0) {
        entries[relative] = _fileEntry(file.key);
      } else {
        final name = relative.substring(0, slash);
        entries[name] = RemoteEntry(
          name: name,
          path: '$directory$name/',
          isDirectory: true,
        );
      }
    }
    return entries.values.toList();
  }

  RemoteEntry _fileEntry(String path) => RemoteEntry(
    name: p.posix.basename(path),
    path: path,
    isDirectory: false,
    size: files[path]!.bytes.length,
    // 同名同长度换版时目录属性保持原样，版本以 HTTP 响应为准。
    modifiedAt: DateTime.utc(2026, 10, 20).millisecondsSinceEpoch,
  );

  @override
  Future<RemoteEntry> stat(String path) async {
    operations++;
    return _fileEntry(path);
  }

  @override
  Future<RemoteLink> link(String path, {bool refresh = false}) async {
    operations++;
    return RemoteLink(
      url: Uri.http('127.0.0.1:${server.port}', '/file', {
        'path': path,
      }).toString(),
    );
  }

  @override
  Future<void> cancelAll() async {}
}

class _DownloadPdf implements RemotePdfDocument {
  _DownloadPdf(this.pageCount, this.render);
  @override
  final int pageCount;
  final Future<Uint8List> Function(int) render;
  @override
  bool get isEncrypted => false;
  @override
  Future<List<PdfOutlineNode>> loadOutline() async => const [];
  @override
  Future<Uint8List> renderPage(int pageNumber) => render(pageNumber);
  @override
  Future<void> dispose() async {}
}

_ZipFixture _originalFixture(Uint8List bytes, {int revision = 1}) =>
    _ZipFixture(
      bytes,
      const [],
      DateTime.utc(2026, 10, 20, 12, 0, revision),
      const [],
      0,
    );

// 只让完整索引的临时文件创建失败。原件和 published.json 均由真实下载器写入。
final class _FailCompleteIndex extends IOOverrides {
  @override
  File createFile(String path) {
    if (p.split(path).contains('cloud-original-downloads') &&
        p.basename(path).startsWith('complete-') &&
        path.endsWith('.json.new')) {
      throw FileSystemException('模拟完整索引写入失败', path);
    }
    return super.createFile(path);
  }
}

final class _HoldIndexStat extends IOOverrides {
  _HoldIndexStat(this.path);
  final String path;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, this.path) ? _DelayedIndex(file, this) : file;
  }
}

class _DelayedIndex extends Fake implements File {
  _DelayedIndex(this.file, this.gate);
  final File file;
  final _HoldIndexStat gate;
  @override
  String get path => file.path;
  @override
  Future<FileStat> stat() async {
    gate.started.complete();
    await gate.release.future.timeout(_deadline);
    return file.stat();
  }
}

// 保留真实文件和文件位置，仅模拟文档提供者每次返回较短的一段。
final class _ShortOriginalReads extends IOOverrides {
  _ShortOriginalReads(this.path);
  final String path;
  int opened = 0;
  int closed = 0;
  int continuations = 0;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, this.path) ? _ShortFile(file, this) : file;
  }
}

class _ShortFile extends Fake implements File {
  _ShortFile(this.file, this.reads);
  final File file;
  final _ShortOriginalReads reads;
  @override
  String get path => file.path;
  @override
  Future<int> length() => file.length();
  @override
  Future<FileStat> stat() => file.stat();
  @override
  bool existsSync() => file.existsSync();
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final input = await file.open(mode: mode);
    reads.opened++;
    return _ShortInput(input, reads);
  }
}

class _ShortInput extends Fake implements RandomAccessFile {
  _ShortInput(this.input, this.reads);
  final RandomAccessFile input;
  final _ShortOriginalReads reads;
  @override
  Future<RandomAccessFile> setPosition(int position) async {
    await input.setPosition(position);
    return this;
  }

  @override
  Future<Uint8List> read(int count) => input.read(count.clamp(0, 113));
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) {
    reads.continuations++;
    return input.readInto(
      buffer,
      start,
      (end ?? buffer.length).clamp(start, start + 509),
    );
  }

  @override
  Future<void> close() async {
    await input.close();
    reads.closed++;
  }
}
