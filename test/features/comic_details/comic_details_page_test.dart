import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:photo_view/photo_view.dart';
import 'package:venera_plus/app_runtime/app_runtime.dart'
    show debugResolveComicTileImageProvider;
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/custom_slider.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/window_frame.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_details/cover_viewer.dart';
import 'package:venera_plus/features/comic_details/favorite.dart';
import 'package:venera_plus/features/comic_details/thumbnails.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/local_comics/local_storage_guard.dart';
import 'package:venera_plus/features/reader/comic_image.dart';
import 'package:venera_plus/features/reader/brightness.dart';
import 'package:venera_plus/features/reader/chapters.dart';
import 'package:venera_plus/features/reader/gesture.dart';
import 'package:venera_plus/features/reader/reader_page.dart';
import 'package:venera_plus/features/reader/reader.dart' show ReaderWithLoading;
import 'package:venera_plus/features/reader/scaffold.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/image_provider/base_image_provider.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/image_provider/reader_image.dart';
import 'package:venera_plus/foundation/image_provider/thumbnail_cache_version.dart';
import 'package:venera_plus/features/sync/data_sync.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/sync_records.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/cache.dart';
import 'package:venera_plus/network/images.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart'
    show RemoteStorageException;
import 'package:venera_plus/routing/comic_navigation.dart';

import '../../widget_test_io.dart';
import '../../support/sqlite.dart';

const _testRoundId = '00000000-0000-4000-8000-000000000001';
const _remoteCoverDirectory = '/manga/flat-comic/';

void main() {
  List<String> captureNotices() {
    final notices = <String>[];
    registerShowMessageHandler((_, message) => notices.add(message));
    addTearDown(
      () => registerShowMessageHandler(
        (context, message) => showToast(context: context, message: message),
      ),
    );
    return notices;
  }

  Future<void> coverDialog(WidgetTester tester) async {
    unawaited(
      App.rootNavigatorKey.currentState!.push<void>(
        MaterialPageRoute(builder: (_) => const Scaffold(body: Text('临时覆盖'))),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('嵌套详情页被根阅读路由覆盖时，点赞失败不跨页提示且可再次点赞', (tester) async {
    final like = Completer<Res<bool>>();
    var calls = 0;
    final fixture = await _createFixture(
      tester,
      grouped: false,
      like: (_, _) {
        return ++calls == 1 ? like.future : Future.value(const Res(true));
      },
    );
    final notices = captureNotices();
    await tester.pumpWidget(
      fixture.withHome(
        Navigator(
          onGenerateRoute: (_) => MaterialPageRoute(
            builder: (_) =>
                ComicPage(id: fixture.comicId, sourceKey: fixture.sourceKey),
          ),
        ),
      ),
    );
    await _waitForText(tester, 'Like');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Like'));
    await tester.pump();
    await coverDialog(tester);
    like.complete(const Res.error('点赞失败'));
    await tester.pumpAndSettle();
    expect(notices, isEmpty);
    expect(find.text('临时覆盖'), findsOneWidget);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Like'));
    await tester.pumpAndSettle();
    expect(find.text('Liked'), findsOneWidget);
  });

  for (final archive in [false, true]) {
    testWidgets('存储切换未完成时提示排队且不启动下载，归档=$archive', (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
        archive: archive
            ? ArchiveDownloader(
                (_) async => Res([
                  ArchiveInfo.fromJson({
                    'id': 'id',
                    'title': '测试归档',
                    'description': '说明',
                  }),
                ]),
                (_, _) async => const Res('https://example.com/archive.zip'),
              )
            : null,
      );
      final notices = captureNotices();
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Download');
      LocalComicStorageGuard.instance.publicationPending = true;
      addTearDown(
        () => LocalComicStorageGuard.instance.publicationPending = false,
      );
      await tester.tap(find.text('Download'));
      await tester.pumpAndSettle();
      if (archive) {
        await tester.tap(find.text('Archive'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('测试归档'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirm'));
        await tester.pumpAndSettle();
      }
      expect(notices, [
        'Download queued. Finish the storage switch to start it.',
      ]);
      expect(LocalManager().downloadingTasks.single.isPaused, isTrue);
      await _pumpAsyncWork(tester, LocalManager().pendingDownloadTaskWrites);
    });
  }

  testWidgets('导入阻写提示显示简体中文译文', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    final notices = captureNotices();
    final previous = AppTranslation.translations;
    addTearDown(() {
      AppTranslation.translations = previous;
      LocalComicStorageGuard.instance.publicationPending = false;
    });
    await AppTranslation.init();
    appdata.settings['language'] = 'zh-CN';
    LocalComicStorageGuard.instance.publicationPending = true;
    await tester.pumpWidget(
      fixture.withHome(const Scaffold(body: ImportComicsDialog())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select'.tl));
    await tester.pumpAndSettle();
    expect(notices, ['请先在存储设置中完成路径切换或恢复旧目录，再写入书库。']);
    expect(tester.takeException(), isNull);
  });

  for (final cancel in [true, false]) {
    for (final success in [true, false]) {
      testWidgets('归档链接返回时弹窗已取消=$cancel，成功=$success，不入队不跨页', (tester) async {
        final link = Completer<Res<String>>();
        var calls = 0;
        final fixture = await _createFixture(
          tester,
          grouped: false,
          archive: ArchiveDownloader(
            (_) async => Res([
              ArchiveInfo.fromJson({
                'id': 'id',
                'title': '测试归档',
                'description': '归档说明',
              }),
            ]),
            (_, _) {
              calls++;
              return link.future;
            },
          ),
        );
        final notices = captureNotices();
        await tester.pumpWidget(fixture.page);
        await _waitForText(tester, 'Download');
        await tester.tap(find.text('Download'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Archive'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('测试归档'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Confirm'));
        await tester.pump();
        expect(calls, 1);
        if (cancel) {
          // 在退出动画结束前完成，弹窗的 context 此时仍 mounted。
          App.rootNavigatorKey.currentState!.pop();
        } else {
          await coverDialog(tester);
        }
        link.complete(
          success
              ? const Res('https://example.com/a.zip')
              : const Res.error('链接失败'),
        );
        await tester.pumpAndSettle();
        expect(notices, isEmpty);
        expect(LocalManager().downloadingTasks, isEmpty);
        if (!cancel) {
          expect(find.text('临时覆盖'), findsOneWidget);
          App.rootNavigatorKey.currentState!.pop();
          await tester.pumpAndSettle();
          expect(find.text('Confirm'), findsOneWidget);
          expect(find.byType(CircularProgressIndicator), findsNothing);
        } else {
          expect(find.byType(ComicPage), findsOneWidget);
          expect(find.text('Confirm'), findsNothing);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final throws in [true, false]) {
    testWidgets('评分被覆盖后恢复提交按钮，抛异常=$throws', (tester) async {
      final result = Completer<Res<bool>>();
      var calls = 0;
      final fixture = await _createFixture(
        tester,
        grouped: false,
        rating: (_, _) {
          return ++calls == 1 ? result.future : Future.value(const Res(true));
        },
      );
      final notices = captureNotices();
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(StarRating));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(StarRating));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Submit'));
      await tester.pump();
      expect(calls, 1);
      await coverDialog(tester);
      if (throws) {
        result.completeError(StateError('评分失败'));
      } else {
        result.complete(const Res(true));
      }
      await tester.pumpAndSettle();
      expect(notices, isEmpty);
      expect(find.text('临时覆盖'), findsOneWidget);
      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Submit'));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(notices, ['Success']);
      expect(find.byType(SimpleDialog), findsNothing);
    });
  }

  for (final leave in [false, true]) {
    for (final outcome in ['success', 'failure', 'exception']) {
      testWidgets('点赞请求 $outcome，退出详情页=$leave', (tester) async {
        final response = Completer<Res<bool>>();
        final calls = <(String, bool)>[];
        final notices = <String>[];
        final fixture = await _createFixture(
          tester,
          grouped: false,
          like: (id, liked) {
            calls.add((id, liked));
            return response.future;
          },
        );
        registerShowMessageHandler((_, message) => notices.add(message));
        addTearDown(
          () => registerShowMessageHandler(
            (context, message) => showToast(context: context, message: message),
          ),
        );
        await tester.pumpWidget(
          fixture.withHome(const Scaffold(body: Text('书库'))),
        );
        final navigator = App.rootNavigatorKey.currentState!;
        unawaited(
          navigator.push<void>(
            MaterialPageRoute(
              builder: (_) =>
                  ComicPage(id: fixture.comicId, sourceKey: fixture.sourceKey),
            ),
          ),
        );
        await _waitForText(tester, 'Like');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Like'));
        await tester.pump();
        expect(calls, [(fixture.comicId, false)]);
        expect(find.byIcon(Icons.favorite_border), findsNothing);
        if (leave) {
          navigator.pop();
          await tester.pumpAndSettle();
          expect(find.byType(ComicPage, skipOffstage: false), findsNothing);
          expect(find.text('书库'), findsOneWidget);
        }
        switch (outcome) {
          case 'success':
            response.complete(const Res(true));
          case 'failure':
            response.complete(const Res.error('点赞失败'));
          default:
            response.completeError(StateError('点赞失败'));
        }
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (leave || outcome == 'success') {
          expect(notices, isEmpty);
        } else {
          expect(notices.single, contains('点赞失败'));
        }
        if (!leave) {
          final liked = outcome == 'success';
          expect(find.text(liked ? 'Liked' : 'Like'), findsOneWidget);
          expect(
            find.byIcon(liked ? Icons.favorite : Icons.favorite_border),
            findsOneWidget,
          );
        }
      });
    }
  }

  test('封面解码宽度使用固定分桶并封顶', () {
    expect(
      [
        1.0,
        1.75,
        2.0,
        2.01,
        2.75,
        3.0,
        3.01,
        4.0,
        5.0,
      ].map(comicCoverCacheWidth),
      [320, 320, 320, 480, 480, 480, 640, 640, 640],
    );
  });

  test(
    'read-only comic info namespaces exclude searchable author and tag fields',
    () {
      expect(isReadOnlyComicInfoNamespaceForTesting('views'), isTrue);
      expect(isReadOnlyComicInfoNamespaceForTesting('浏览量'), isTrue);
      expect(isReadOnlyComicInfoNamespaceForTesting('last update'), isTrue);
      expect(isReadOnlyComicInfoNamespaceForTesting('作者'), isFalse);
      expect(isReadOnlyComicInfoNamespaceForTesting('标签'), isFalse);

      expect(isReadOnlyComicInfoNamespaceForTesting('artist'), isFalse);
      expect(isReadOnlyComicInfoNamespaceForTesting('language'), isFalse);

      expect(isAuthorNamespace('author'), isTrue);
      expect(isAuthorNamespace('artist'), isTrue);
      expect(isAuthorNamespace('language'), isFalse);
    },
  );

  for (final reader in [false, true]) {
    testWidgets(
      'source failure loads once per attempt (reader=$reader)',
      (tester) async {
        var calls = 0;
        final fixture = await _createFixture(
          tester,
          grouped: false,
          loadComicDetails: (id) async {
            calls++;
            return const Res.error('Source rejected request');
          },
        );
        await tester.pumpWidget(
          reader
              ? fixture.withHome(
                  ReaderWithLoading(
                    id: fixture.comicId,
                    sourceKey: fixture.sourceKey,
                  ),
                )
              : fixture.page,
        );
        for (var attempt = 1; attempt <= 2; attempt++) {
          if (attempt == 2) await tester.tap(find.text('Retry'));
          await tester.pump();
          await tester.pump();
          expect(find.text('Source rejected request'), findsOneWidget);
          expect(calls, attempt);
          await tester.pump(const Duration(milliseconds: 800));
          expect(calls, attempt);
        }
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets(
    'source failure keeps downloaded details and manual retry',
    (tester) async {
      var calls = 0;
      final fixture = await _createFixture(
        tester,
        grouped: false,
        loadComicDetails: (id) async {
          calls++;
          return const Res.error('Source unavailable');
        },
      );
      final local = LocalComic(
        id: fixture.comicId,
        title: 'Downloaded comic',
        subtitle: '',
        tags: const [],
        directory: File(fixture.imageUrls.first.substring(7)).parent.path,
        chapters: null,
        cover: 'page-1.png',
        comicType: fixture.type,
        downloadedChapters: const [],
        createdAt: DateTime(2026),
      );
      await runWidgetIo(tester, () => LocalManager().add(local));
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Showing downloaded details');
      expect(find.text('Read'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byType(NetworkError), findsNothing);
      expect(calls, 1);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      await tester.pump();
      expect(calls, 2);
      await tester.pump(const Duration(milliseconds: 800));
      expect(calls, 2);
      expect(find.text('Showing downloaded details'), findsOneWidget);
      expect(find.text('Read'), findsOneWidget);
    },
    skip: !isSqliteAvailable(),
  );

  for (final (entry, choice) in const [
    ('details', null),
    ('reader', null),
    ('direct-reader', null),
    ('details', 'transfer'),
    ('reader', 'transfer'),
    ('details', 'original'),
    ('reader', 'target'),
    ('details', 'cancel'),
    ('reader', 'back'),
    ('details', 'number'),
    ('details', 'manual'),
    ('reader', 'manual-back'),
  ]) {
    final fromReader = entry != 'details';
    final directReader = entry == 'direct-reader';
    final matching = choice != null;
    final manual = choice == 'manual' || choice == 'manual-back';
    final conflict = matching && choice != 'transfer';
    final originalPage = matching ? 2 : 3;
    final autoContinue = fromReader && (matching || directReader);
    testWidgets(
      switch (choice) {
        'number' => '换源将纯数字与话数匹配后可选择原来源的较早页码',
        'manual' => '换源手选对应章节后仍可选择保留哪份进度',
        'manual-back' => '换源手动选章时返回不修改历史和收藏',
        null =>
          'source preview and confirmation replace the active page (entry=$entry)',
        _ => '换源按同名章节续读（入口 $entry，选择 $choice）',
      },
      (tester) async {
        final fixture = await _createFixture(tester, grouped: false);
        if (choice == 'number') {
          fixture.details.chapters!.allChapters['c2'] = '47';
        }
        final targetKey = '${fixture.sourceKey}_replacement';
        final target = ComicDetails.fromJson({
          'title': 'Alternate source',
          'cover': fixture.imageUrls.last,
          'description': 'Alternate description',
          'tags': <String, dynamic>{},
          'chapters': matching
              ? {
                  'intro': 'Intro',
                  'alt-1': 'Chapter One',
                  'alt-2': switch (choice) {
                    'number' => '第47話',
                    'manual' || 'manual-back' => 'Other edition',
                    _ => 'Chapter Two',
                  },
                }
              : {'different-chapter': 'Different chapter'},
          'sourceKey': targetKey,
          'comicId': 'replacement',
        });
        final candidate = Comic(
          'Alternate source',
          target.cover,
          target.id,
          null,
          null,
          '',
          targetKey,
          null,
          null,
        );
        final searches = <String>[];
        ComicSourceManager().add(
          _comicSource(
            sourceKey: targetKey,
            details: target,
            imageUrls: fixture.imageUrls,
            requestedChapterIds: [],
            searchPageData: SearchPageData(const [], (
              keyword,
              page,
              options,
            ) async {
              searches.add(keyword);
              return Res([candidate], subData: 1);
            }, null),
          ),
        );
        addTearDown(() => ComicSourceManager().remove(targetKey));
        appdata.settings['bangumiBindings'] = <String, dynamic>{};
        appdata.settings['searchSources'] = [targetKey];
        final favorites = LocalFavoritesManager() as _TestFavorites;
        if (matching || fromReader) {
          final original = fixture.makeHistory(ep: 2, page: originalPage);
          if (matching) original.readEpisode.addAll({'1', '2'});
          fixture.histories.addHistory(original);
        }
        if (conflict) {
          fixture.histories.addHistory(
            History.fromModel(
              model: target,
              ep: 3,
              page: 3,
              readChapters: {'1', '3'},
            ),
          );
        } else if (directReader) {
          fixture.histories.addHistory(
            History.fromModel(model: target, ep: 1, page: 2),
          );
        }
        History? targetHistory() =>
            fixture.histories.find(target.id, target.comicType);
        final savedProgress = targetHistory()?.readingProgress?.toJson();
        final savedTime = targetHistory()?.time;

        void expectOriginalProgress() {
          final history = fixture.histories.find(
            fixture.comicId,
            fixture.type,
          )!;
          expect(history.resumePosition?.ep, 2);
          expect(history.resumePosition?.page, originalPage);
          if (matching) expect(history.readEpisode, {'1', '2'});
        }

        void expectTargetUnchanged() {
          final history = targetHistory();
          expect(history?.time, savedTime);
          expect(history?.readingProgress?.toJson(), savedProgress);
          if (conflict) expect(history?.readEpisode, {'1', '3'});
          if (directReader) expect(history?.page, 2);
        }

        await tester.pumpWidget(
          directReader
              ? MaterialApp(
                  navigatorKey: App.rootNavigatorKey,
                  builder: (context, child) => WindowFrame(child!),
                  home: ReaderWithLoading(
                    id: fixture.comicId,
                    sourceKey: fixture.sourceKey,
                  ),
                )
              : fixture.page,
        );
        if (!directReader) {
          await _waitForText(
            tester,
            matching || fromReader ? 'Continue' : 'Read',
          );
        }
        if (fromReader) {
          if (!directReader) await tester.tap(find.text('Continue'));
          final reader = await _waitForReaderRoute(tester);
          await _waitForReader(tester, reader, originalPage);
          tester
              .state<ReaderScaffoldState>(find.byType(ReaderScaffold))
              .openOrClose();
          await tester.pumpAndSettle();
        }
        expect(find.byIcon(Icons.share), findsNothing);
        await tester.tap(find.byIcon(Icons.more_horiz));
        await tester.pumpAndSettle();
        expect(find.text('Share'), findsOneWidget);
        await tester.tap(find.text('Switch source'));
        await tester.pumpAndSettle();
        expect(searches, ['Fixture Comic']);
        await tester.tap(find.byType(SimpleComicTile));
        await tester.pumpAndSettle();
        expect(find.text('Alternate description'), findsOneWidget);
        if (!matching) expect(find.text('Different chapter'), findsOneWidget);
        expect(
          tester
              .widget<ComicChaptersView>(find.byType(ComicChaptersView))
              .readChapter,
          isNull,
        );
        expect(find.byKey(const Key('use-comic-source')), findsOneWidget);
        expect(favorites.replacements, isEmpty);
        expectTargetUnchanged();
        if (!matching) {
          await tester.pageBack();
          await tester.pumpAndSettle();
          expect(favorites.replacements, isEmpty);

          // 从来源的完整搜索结果进入预览并确认换源。
          await tester.tap(find.text('Comic details test source'));
          await tester.pumpAndSettle();
          final grid = tester.widget<SliverGridComics>(
            find.byType(SliverGridComics),
          );
          grid.onTap!(grid.comics.single, 0);
          await tester.pumpAndSettle();
        }
        await tester.tap(find.byKey(const Key('use-comic-source')));
        if (manual || (!matching && fromReader)) {
          await _waitForText(tester, 'Choose a matching chapter');
          await tester.pumpAndSettle();
          expect(favorites.replacements, isEmpty);
          expectTargetUnchanged();
          expect(find.text('Original reading position'), findsOneWidget);
          if (!matching) {
            await tester.tap(find.text('Switch without copying progress'));
          } else if (choice == 'manual') {
            expect(
              find.descendant(
                of: find.widgetWithText(ListTile, 'Original reading position'),
                matching: find.textContaining('Chapter Two'),
              ),
              findsOneWidget,
            );
            await tester.tap(find.text('Other edition'));
          }
        }
        if (conflict) {
          final original = find.byKey(const Key('source-progress-original'));
          final targetOption = find.byKey(const Key('source-progress-target'));
          if (choice != 'manual-back') {
            await _waitForText(tester, 'Choose where to continue');
            await tester.pumpAndSettle();
            expect(original, findsOneWidget);
            expect(targetOption, findsOneWidget);
            expect(favorites.replacements, isEmpty);
            expectTargetUnchanged();
            if (choice == 'number') {
              expect(find.text('第47話 - Page 2'), findsOneWidget);
              expect(find.text('第47話 - Page 3'), findsOneWidget);
            }
          }
          if (choice == 'cancel' ||
              choice == 'back' ||
              choice == 'manual-back') {
            if (choice == 'cancel') {
              await tester.tap(find.text('Cancel'));
            } else {
              await tester.binding.handlePopRoute();
            }
            await tester.pumpAndSettle();
            await _pumpAsyncWork(
              tester,
              fixture.histories.waitForAsyncWrites(),
            );
            expect(original, findsNothing);
            expect(favorites.replacements, isEmpty);
            expectTargetUnchanged();
            expectOriginalProgress();
            if (fromReader) {
              expect(
                tester.widget<Reader>(find.byType(Reader)).cid,
                fixture.comicId,
              );
              await _popReader(tester, fixture);
            } else {
              expect(
                tester.widget<ComicPage>(find.byType(ComicPage)).sourceKey,
                fixture.sourceKey,
              );
            }
            return;
          }
          await tester.tap(choice == 'target' ? targetOption : original);
        }
        if (!autoContinue) {
          final label = matching ? 'Continue' : 'Read';
          final replacement = find.byWidgetPredicate(
            (widget) =>
                widget is ComicPage &&
                !widget.selectSource &&
                widget.id == target.id &&
                widget.sourceKey == targetKey,
          );
          final readButton = find.descendant(
            of: replacement,
            matching: find.widgetWithText(FilledButton, label),
          );
          final clock = Stopwatch()..start();
          while (true) {
            final element = replacement.evaluate().singleOrNull;
            final route = element == null ? null : ModalRoute.of(element);
            if (route != null &&
                route.isCurrent &&
                route.animation?.isCompleted == true &&
                readButton.evaluate().isNotEmpty) {
              break;
            }
            if (clock.elapsed >= const Duration(seconds: 10)) {
              fail(
                'Timed out waiting for the current details page for '
                '${target.id} ($targetKey) to finish its transition and show '
                'the $label button.',
              );
            }
            await tester.pump(const Duration(milliseconds: 20));
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
          }
          if (matching) {
            expect(find.byType(Reader), findsNothing);
            expect(targetHistory()!.readEpisode, containsAll(['2', '3']));
            await tester.tap(readButton);
          }
        }
        if (matching || directReader) {
          final expectedPage = choice == 'target' ? 3 : 2;
          Future<void> verifyReader() async {
            final reader = await _waitForReaderRoute(
              tester,
              comicId: target.id,
            );
            await _waitForReader(tester, reader, expectedPage);
            expect(reader.cid, target.id);
            expect(reader.chapter, matching ? 3 : 1);
            expect(reader.page, expectedPage);
            await _popReader(tester, fixture);
          }

          await verifyReader();
          if (choice == 'original') {
            // 从持久化记录再次打开，较远的旧进度不能覆盖本次选择。
            await _pumpAsyncWork(
              tester,
              fixture.histories.waitForAsyncWrites(),
            );
            fixture.histories.cachedHistories.clear();
            await tester.tap(find.text('Continue'));
            await verifyReader();
          }
          if (matching) {
            final saved = targetHistory()!;
            expect(saved.resumePosition?.chapterId, 'alt-2');
            expect(saved.resumePosition?.page, expectedPage);
            if (!conflict) expect(saved.readEpisode, {'2', '3'});
          }
        }
        expect(favorites.replacements, [
          (fixture.comicId, fixture.type, target.id),
        ]);
        final pages = tester.widgetList<ComicPage>(
          find.byType(ComicPage, skipOffstage: false),
        );
        expect(pages, hasLength(1));
        expect(pages.single.sourceKey, targetKey);
        expect(find.byType(Reader), findsNothing);
        if (fromReader || matching) expectOriginalProgress();
        expect(tester.takeException(), isNull);
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets(
    'opening tracked details discovers chapters without consuming them',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      LocalFavoritesManager.cache = null;
      final manager = LocalFavoritesManager();
      addTearDown(() async {
        await _pumpAsyncWork(tester, manager.waitForPendingReads());
        await _pumpAsyncWork(tester, appdata.saveData(false));
        manager.close();
      });
      await runWidgetIo(tester, () async {
        await manager.init();
        manager.createFolder('Home');
        manager.addComic(
          'Home',
          FavoriteItem(
            id: fixture.comicId,
            name: fixture.details.title,
            coverPath: fixture.details.cover,
            author: '',
            type: fixture.type,
            tags: const [],
          ),
          null,
          ComicUpdateSnapshot.fromChapters({'c1': 'Chapter One'}),
        );
      });
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await _scrollUntilVisible(tester, find.textContaining('Chapter Two'));
      expect(manager.hasNewUpdate(fixture.comicId, fixture.type), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
      await runWidgetIo(tester, () async {
        await manager.waitForPendingReads();
        manager.close();
        await manager.init();
      });
      expect(manager.hasNewUpdate(fixture.comicId, fixture.type), isTrue);
    },
    skip: !isSqliteAvailable(),
  );

  for (final multi in [false, true]) {
    Future<List<(String, bool, Completer<Res<bool>>)>> openNetworkPanel(
      WidgetTester tester,
    ) async {
      final requests = <(String, bool, Completer<Res<bool>>)>[];
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
        favoriteData: FavoriteData(
          key: 'test-favorites',
          title: 'Favorites',
          multiFolder: multi,
          singleFolderForSingleComic: multi,
          loadComic: null,
          loadNext: null,
          loadFolders: multi
              ? ([id]) async => const Res({
                  'x': 'Folder X',
                  'y': 'Folder Y',
                }, subData: <String>[])
              : null,
          addOrDelFavorite: (_, folder, adding, _) {
            final result = Completer<Res<bool>>();
            requests.add((folder, adding, result));
            return result.future;
          },
        ),
      );
      ComicSource.find(fixture.sourceKey)!.setAccount('ok');
      appdata.settings['autoCloseFavoritePanel'] = false;
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('comic-detail-favorite')));
      await tester.pumpAndSettle();
      return requests;
    }

    String title() => multi ? 'Folder X' : 'Network Favorites'.tl;
    Finder row() => find.widgetWithText(ListTile, title());
    Finder body() => find.descendant(of: row(), matching: find.text(title()));
    Finder button(String label) =>
        find.descendant(of: row(), matching: find.text(label.tl));

    testWidgets('网络收藏快速成功后重绘前旧按钮与旧行不能反向提交 (multi=$multi)', (tester) async {
      captureNotices();
      final requests = await openNetworkPanel(tester);
      final network = tester
          .widget<ComicFavoritePanel>(find.byType(ComicFavoritePanel))
          .networkState!;
      for (final adding in [true, false]) {
        final count = requests.length;
        final oldRow = tester.widget<ListTile>(row());
        final action = button(adding ? 'Add' : 'Remove');
        await tester.tap(adding ? body() : action);
        expect(requests, hasLength(count + 1));
        expect(requests.last.$2, adding);
        requests.last.$3.complete(const Res(true));
        // 仅让 Future 的完成回调执行，不推进帧。旧界面仍展示刚才的动作。
        await Future<void>.value();
        expect(network.isFavorite, adding);
        expect(tester.widget<ListTile>(row()), same(oldRow));
        expect(action, findsOneWidget);
        await tester.tap(action);
        await tester.tap(body());
        expect(requests, hasLength(count + 1));
        await tester.pumpAndSettle();
        expect(button(adding ? 'Remove' : 'Add'), findsOneWidget);
      }
    }, skip: !isSqliteAvailable());

    testWidgets('网络收藏整行与按钮互斥，失败可重试 (multi=$multi)', (tester) async {
      final notices = captureNotices();
      final requests = await openNetworkPanel(tester);
      for (final adding in [true, false]) {
        final count = requests.length;
        final action = button(adding ? 'Add' : 'Remove');
        final point = tester.getCenter(action);
        await tester.tap(body());
        // 同一帧按钮尚未被进度指示器替换，仍须拦住重复点击。
        await tester.tap(action);
        await tester.pump();
        expect(tester.widget<ListTile>(row()).onTap, isNull);
        await tester.tap(body());
        await tester.tapAt(point);
        if (multi) {
          final other = find.widgetWithText(ListTile, 'Folder Y');
          expect(tester.widget<ListTile>(other).onTap, isNull);
          await tester.tap(find.text('Folder Y'));
        }
        expect(requests, hasLength(count + 1));
        expect(requests.last.$1, multi ? 'x' : '');
        expect(requests.last.$2, adding);
        requests.last.$3.complete(const Res(true));
        await tester.pumpAndSettle();
        expect(button(adding ? 'Remove' : 'Add'), findsOneWidget);
        if (multi) {
          expect(
            tester
                .widget<ListTile>(find.widgetWithText(ListTile, 'Folder Y'))
                .onTap,
            adding ? isNull : isNotNull,
          );
        }
      }
      await tester.tap(button('Add'));
      await tester.tap(body());
      expect(requests, hasLength(3));
      requests.last.$3.complete(const Res.error('failed'));
      await tester.pumpAndSettle();
      expect(notices.last, 'failed');
      await tester.tap(body());
      expect(requests, hasLength(4));
      requests.last.$3.complete(const Res(true));
      await tester.pumpAndSettle();
      expect(button('Remove'), findsOneWidget);
    }, skip: !isSqliteAvailable());

    testWidgets('同源切换登录会话后不复用旧收藏和在途请求 (multi=$multi)', (tester) async {
      final old = Completer<Res<bool>>();
      final current = Completer<Res<bool>>();
      final calls = <bool>[];
      final data = FavoriteData(
        key: 'test-favorites',
        title: 'Favorites',
        multiFolder: multi,
        loadComic: null,
        loadNext: null,
        loadFolders: multi
            ? ([id]) async => const Res({'x': 'Folder X'}, subData: <String>[])
            : null,
        addOrDelFavorite: (_, _, adding, _) {
          calls.add(adding);
          if (calls.length == 1) return Future.value(const Res(true));
          return calls.length == 2 ? old.future : current.future;
        },
      );
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
        favoriteData: data,
      );
      final manager = ComicSourceManager();
      final source = manager.find(fixture.sourceKey)!;
      source.setAccount('ok');
      appdata.settings['autoCloseFavoritePanel'] = false;
      final notices = captureNotices();
      final favorite = find.byKey(const Key('comic-detail-favorite'));
      final panel = find.byType(ComicFavoritePanel);
      Finder button(String text) =>
          find.descendant(of: panel, matching: find.text(text.tl));
      Future<void> open() async {
        await tester.tap(favorite);
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await tester.pumpAndSettle();
      await open();
      await tester.tap(button('Add'));
      await tester.pumpAndSettle();
      await tester.tap(button('Remove'));
      await tester.pump();
      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(calls, [true, false]);
      expect(
        find.descendant(of: favorite, matching: find.byIcon(Icons.bookmark)),
        findsOneWidget,
      );
      if (multi) {
        manager.remove(fixture.sourceKey);
        manager.add(
          _comicSource(
            sourceKey: fixture.sourceKey,
            details: fixture.details,
            imageUrls: fixture.imageUrls,
            requestedChapterIds: fixture.requestedChapterIds,
            favoriteData: data,
          )..setAccount('ok'),
        );
      } else {
        source.setAccount(null);
        source.setAccount('ok');
        manager.notifyStateChange();
      }
      await tester.pump();
      expect(
        find.descendant(of: favorite, matching: find.byIcon(Icons.bookmark)),
        findsNothing,
      );
      notices.clear();
      await open();
      expect(button('Add'), findsOneWidget);
      await tester.tap(button('Add'));
      await tester.pump();
      expect(calls, [true, false, true]);
      appdata.settings['autoCloseFavoritePanel'] = true;
      old.complete(const Res(true));
      await tester.pump();
      await tester.pump();
      expect(panel, findsOneWidget);
      expect(
        find.descendant(
          of: panel,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(notices, isEmpty);
      current.complete(const Res(true));
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
      expect(
        find.descendant(of: favorite, matching: find.byIcon(Icons.bookmark)),
        findsOneWidget,
      );
      expect(notices, hasLength(1));
      expect(tester.takeException(), isNull);
    }, skip: !isSqliteAvailable());

    testWidgets('网络收藏重开共享在途状态，旧面板迟到响应不覆盖新结果 (multi=$multi)', (tester) async {
      final requests = <(String, bool, Completer<Res<bool>>)>[];
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
        favoriteData: FavoriteData(
          key: 'test-favorites',
          title: 'Favorites',
          multiFolder: multi,
          loadComic: null,
          loadNext: null,
          loadFolders: multi
              ? ([id]) async => const Res(
                  {'x': 'Folder X', 'y': 'Folder Y'},
                  subData: ['x'],
                )
              : null,
          addOrDelFavorite: (cid, folder, adding, _) {
            final result = Completer<Res<bool>>();
            requests.add((folder, adding, result));
            return result.future;
          },
        ),
      );
      ComicSource.find(fixture.sourceKey)!.data['account'] = ['test'];
      appdata.settings['autoCloseFavoritePanel'] = false;
      final notices = captureNotices();
      final favorite = find.byKey(const Key('comic-detail-favorite'));
      final panel = find.byType(ComicFavoritePanel);
      Finder button(String text, [String? name]) => find.descendant(
        of: name == null ? panel : find.widgetWithText(ListTile, name),
        matching: find.text(text.tl),
      );
      Future<void> open() async {
        await tester.tap(favorite);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        expect(panel, findsOneWidget);
      }

      Future<void> close() async {
        App.rootNavigatorKey.currentState!.pop();
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await tester.pumpAndSettle();
      await open();
      await tester.tap(multi ? button('Remove', 'Folder X') : button('Add'));
      await tester.pump();
      expect(requests.single.$1, multi ? 'x' : '');
      expect(requests.single.$2, !multi);
      await close();
      await open();
      expect(
        find.descendant(
          of: panel,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      if (multi) {
        await tester.tap(button('Add', 'Folder Y'));
        await tester.pump();
        expect(requests.last.$1, 'y');
        expect(requests.last.$2, isTrue);
        requests.last.$3.complete(const Res(true));
        await tester.pump();
        await tester.pump();
        expect(button('Remove', 'Folder Y'), findsOneWidget);
      }
      notices.clear();
      appdata.settings['autoCloseFavoritePanel'] = true;
      requests.first.$3.complete(const Res(true));
      await tester.pumpAndSettle();
      expect(panel, findsOneWidget);
      expect(notices, isEmpty);
      if (multi) {
        expect(button('Add', 'Folder X'), findsOneWidget);
      }
      final remove = button('Remove', multi ? 'Folder Y' : null);
      expect(remove, findsOneWidget);
      await tester.tap(remove);
      await tester.pump();
      final pending = requests.last.$3;
      expect(requests.length, multi ? 3 : 2);
      expect(requests.last.$2, isFalse);
      await close();
      expect(
        find.descendant(of: favorite, matching: find.byIcon(Icons.bookmark)),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      pending.complete(
        multi ? const Res(true) : const Res.error('late failure'),
      );
      await tester.pump();
      expect(notices, isEmpty);
      expect(tester.takeException(), isNull);
    }, skip: !isSqliteAvailable());
  }

  testWidgets('阅读器可从换源上方查看当前漫画详情，返回保留原章节和页码', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        theme: const ModernTheme().apply(ThemeData()),
        builder: (_, child) => WindowFrame(child!),
        home: ReaderWithLoading(
          id: fixture.comicId,
          sourceKey: fixture.sourceKey,
          initialEp: 2,
          initialPage: 3,
        ),
      ),
    );
    final reader = await _waitForReaderRoute(tester);
    await _waitForReader(tester, reader, 3);
    final controller = reader.imageViewController;
    final scaffold = tester.state<ReaderScaffoldState>(
      find.byType(ReaderScaffold),
    );
    scaffold.openOrClose();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    final details = find.text('Details');
    expect(
      tester.getBottomLeft(details).dy,
      lessThan(tester.getTopLeft(find.text('Switch source')).dy),
    );
    await tester.tap(details);
    await _waitForText(tester, 'Fixture Author');
    await tester.pumpAndSettle();
    final page = tester.widget<ComicPage>(find.byType(ComicPage));
    expect(page.id, fixture.comicId);
    expect(page.sourceKey, fixture.sourceKey);
    expect(page.comicType, fixture.type);
    expect(find.text('Continue'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ComicPage), findsNothing);
    expect(tester.state<ReaderState>(find.byType(Reader)), same(reader));
    expect(reader.imageViewController, same(controller));
    expect(reader.chapter, 2);
    expect(reader.page, 3);
    expect(_visibleReaderPage(3), findsOneWidget);
    expect(fixture.requestedChapterIds, ['c2']);
    expect(tester.takeException(), isNull);
  }, skip: !isSqliteAvailable());

  testWidgets('现代桌面详情单栏按钮等大且阅读靠右，宽屏两栏都用纯色背景', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(700, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        theme: const ModernTheme().apply(
          ThemeData(platform: TargetPlatform.windows),
        ),
        home: ComicPage(id: fixture.comicId, sourceKey: fixture.sourceKey),
      ),
    );
    await _waitForText(tester, 'Read');
    await tester.pumpAndSettle();
    Finder action(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    final read = action('Read');
    final download = action('Download');
    final heading = find.text('Fixture Author');
    BoxDecoration panel(Finder child) {
      final container = find.ancestor(
        of: child,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is AnimatedContainer && widget.decoration is BoxDecoration,
        ),
      );
      return tester.widget<AnimatedContainer>(container.first).decoration!
          as BoxDecoration;
    }

    for (final width in [700.0, 1200.0, 320.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpAndSettle();
      final left = tester.getRect(download);
      final right = tester.getRect(read);
      if (width == 1200) {
        expect(right.right, lessThan(tester.getTopLeft(heading).dx));
        expect(right.bottom, lessThanOrEqualTo(left.top));
        final background = Theme.of(
          tester.element(read),
        ).colorScheme.surfaceContainerLow;
        for (final area in [read, heading]) {
          expect(panel(area).gradient, isNull);
          expect(panel(area).color, background);
        }
      } else {
        expect(left.right, lessThan(right.left));
        expect(left.top, right.top);
        expect(left.size, right.size);
        expect(panel(heading).gradient, isA<LinearGradient>());
      }
      expect(tester.takeException(), isNull);
    }
  }, skip: !isSqliteAvailable());

  testWidgets('现代手机详情的下载在左，阅读和继续在右且两侧等大', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final (platform, label) in [
      (TargetPlatform.android, 'Read'),
      (TargetPlatform.iOS, 'Continue'),
    ]) {
      if (label == 'Continue') {
        fixture.histories.addHistory(fixture.makeHistory(ep: 1, page: 2));
      }
      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          theme: const ModernTheme().apply(ThemeData(platform: platform)),
          home: ComicPage(id: fixture.comicId, sourceKey: fixture.sourceKey),
        ),
      );
      await _waitForText(tester, label);
      await tester.pumpAndSettle();
      Finder action(String text) => find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate((w) => w is FilledButton),
      );
      for (final width in [390.0, 320.0]) {
        tester.view.physicalSize = Size(width, 844);
        await tester.pumpAndSettle();
        final download = tester.getRect(action('Download'));
        final read = tester.getRect(action(label));
        expect(download.right, lessThan(read.left));
        expect(download.top, read.top);
        expect(download.size, read.size);
        expect(action(label).hitTestable(), findsOneWidget);
        expect(action('Download').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  }, skip: !isSqliteAvailable());

  for (final modern in [false, true]) {
    testWidgets('网络详情挂起时复用列表信息，未取得目录前不开放阅读 (modern=$modern)', (tester) async {
      final response = Completer<Res<ComicDetails>>();
      final fixture = await _createFixture(
        tester,
        grouped: false,
        loadComicDetails: (_) => response.future,
      );
      final item = Comic.fromJson({
        'id': fixture.comicId,
        'title': 'List title',
        'cover': '',
        'subtitle': 'List author',
        'description': 'List description',
        'tags': ['genre:Drama', 'Drama', ' '],
      }, fixture.sourceKey);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          theme: modern ? const ModernTheme().apply(ThemeData()) : null,
          builder: (context, child) => WindowFrame(child!),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => openComic(context, item, read: false),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('List author'), findsOneWidget);
      expect(find.text('List description'), findsOneWidget);
      expect(find.text('Drama'), findsOneWidget);
      expect(find.text('Read'), findsNothing);
      response.complete(Res(fixture.details));
      await _waitForText(tester, 'Read');
      expect(find.text('List author'), findsNothing);
      expect(find.text('Fixture Author'), findsOneWidget);
    }, skip: !isSqliteAvailable());
  }

  for (final outcome in ['更新目录', '失败重试', '切换账号']) {
    testWidgets('缓存目录先显示，刷新保留用户操作（$outcome）', (tester) async {
      final response = Completer<Res<ComicDetails>>();
      var loads = 0;
      late final _ComicDetailsFixture fixture;
      fixture = await _createFixture(
        tester,
        grouped: false,
        scripted: true,
        like: (_, _) async => const Res(true),
        loadComicDetails: (_) async {
          loads++;
          if (loads == 1) return Res(fixture.details);
          if (loads == 2) return response.future;
          return Res(
            ComicDetails.fromJson({
              ...fixture.details.toJson(),
              'title': 'Retried',
            }),
          );
        },
      );
      final source = ComicSource.find(fixture.sourceKey)!;
      await runWidgetIo(tester, () async {
        await CacheManager.resetForTesting();
        CacheManager.debugDisableInitialScan = true;
        await source.loadComicInfoForReading(fixture.comicId);
      });
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runWidgetIo(tester, CacheManager.resetForTesting);
      });
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      expect(loads, 2);
      expect(response.isCompleted, isFalse);
      expect(find.byType(ComicChaptersView), findsOneWidget);
      expect(find.text('Fixture Author'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.favorite_border));
      await tester.pump();
      expect(find.byIcon(Icons.favorite), findsOneWidget);
      if (outcome == '切换账号') {
        source.setAccount('ok');
        ComicSourceManager().notifyStateChange();
        await tester.pump();
        expect(find.byIcon(Icons.favorite), findsNothing);
        await _waitForText(tester, 'Retried');
        response.complete(Res(fixture.details));
        await tester.pump();
        expect(find.text('Retried'), findsWidgets);
        expect(find.byIcon(Icons.favorite_border), findsOneWidget);
        expect(loads, 3);
        return;
      }
      final fail = outcome == '失败重试';
      response.complete(
        fail
            ? const Res.error('offline')
            : Res(
                ComicDetails.fromJson({
                  ...fixture.details.toJson(),
                  'title': 'Updated',
                  'chapters': {'c1': 'First', 'c2': 'Second', 'c3': 'New'},
                }),
              ),
      );
      if (fail) {
        await _waitForText(tester, 'Retry');
        expect(find.text('Read'), findsOneWidget);
        expect(find.byType(NetworkError), findsNothing);
        expect(find.byIcon(Icons.favorite), findsOneWidget);
        await tester.tap(find.text('Retry'));
        await _waitForText(tester, 'Retried');
        expect(loads, 3);
      } else {
        await _waitForText(tester, 'Updated');
        expect(find.byIcon(Icons.favorite), findsOneWidget);
        expect(
          tester
              .widget<ComicChaptersView>(find.byType(ComicChaptersView))
              .chapters
              .length,
          3,
        );
      }
    }, skip: !isSqliteAvailable());
  }

  testWidgets('延后推荐接近可视范围才请求，局部失败和重试不阻塞阅读', (tester) async {
    var requests = 0;
    final fixture = await _createFixture(
      tester,
      grouped: false,
      loadRecommendations: (_) async =>
          ++requests == 1 ? const Res.error('offline') : const Res(<Comic>[]),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 380);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(fixture.page);
    await _waitForText(tester, 'Read');
    expect(requests, 0);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(ComicPage),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    for (var i = 0; i < 8 && find.text('Retry').evaluate().isEmpty; i++) {
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pump();
    }
    expect(requests, 1);
    expect(find.text('Retry'), findsOneWidget);
    await tester.ensureVisible(find.text('Retry'));
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();
    expect(requests, 2);
    expect(find.text('Retry'), findsNothing);
    scroll.jumpTo(0);
    await tester.pump();
    expect(find.text('Read'), findsOneWidget);
  }, skip: !isSqliteAvailable());

  for (final disposed in [false, true]) {
    testWidgets(
      'favorite folders finish after details load (disposed=$disposed)',
      (tester) async {
        final folders = Completer<Res<Map<String, String>>>();
        final foldersRequested = Completer<void>();
        final fixture = await _createFixture(
          tester,
          grouped: false,
          chapterless: true,
          favoriteData: FavoriteData(
            key: 'test-favorites',
            title: 'Favorites',
            multiFolder: true,
            loadComic: null,
            loadNext: null,
            loadFolders: ([comicId]) {
              foldersRequested.complete();
              return folders.future;
            },
          ),
        );
        ComicSource.find(fixture.sourceKey)!.data['account'] = ['test'];

        await tester.pumpWidget(fixture.page);
        await _pumpAsyncWork(tester, foldersRequested.future);
        await _waitForText(tester, 'Read');
        expect(folders.isCompleted, isFalse);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, 'Read'))
              .onPressed,
          isNotNull,
        );
        if (disposed) {
          await tester.pumpWidget(const SizedBox.shrink());
        } else {
          await tester.tap(find.text('Read'));
          await _waitForReaderRoute(tester);
          expect(folders.isCompleted, isFalse);
          App.rootNavigatorKey.currentState!.pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
        }
        folders.complete(
          const Res({'folder': 'Favorites'}, subData: ['folder']),
        );
        await tester.pump();

        if (!disposed) {
          await _waitForText(tester, 'Favorite');
          expect(
            find.descendant(
              of: find.byKey(const Key('comic-detail-favorite')),
              matching: find.byIcon(Icons.bookmark),
            ),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets(
    'pull down toggles a bookmark and excludes menu, cancellation, multitouch and zoom',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      fixture.histories.addHistory(fixture.makeHistory(ep: 1, page: 1));
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await _waitForReader(tester, reader, 1);
      await tester.pumpAndSettle();
      final scaffold = tester.state<ReaderScaffoldState>(
        find.byType(ReaderScaffold),
      );
      final start = tester.getCenter(find.byType(ReaderGestureDetector));
      int count() =>
          ImageFavoriteManager()
              .find(fixture.comicId, fixture.sourceKey)
              ?.bookmarks
              .length ??
          0;
      Future<void> pull(Offset delta) async {
        await tester.dragFrom(start, delta);
        await tester.pumpAndSettle();
      }

      await pull(const Offset(0, 150));
      expect(count(), 1);
      await pull(const Offset(0, 150));
      expect(count(), 0);
      await pull(const Offset(0, -150));
      expect(count(), 0);
      final canceled = await tester.startGesture(start);
      await canceled.moveBy(const Offset(0, 150));
      await canceled.cancel();
      await tester.pumpAndSettle();
      expect(count(), 0);
      final first = await tester.startGesture(start);
      final second = await tester.startGesture(
        start + const Offset(30, 0),
        pointer: 2,
      );
      await first.moveBy(const Offset(0, 150));
      await first.up();
      await second.up();
      await tester.pumpAndSettle();
      expect(count(), 0);
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      await pull(const Offset(0, 150));
      expect(count(), 0);
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      reader.mode = ReaderMode.galleryTopToBottom;
      reader.update();
      await tester.pumpAndSettle();
      await pull(const Offset(0, 150));
      expect(count(), 0);
      reader.mode = ReaderMode.galleryLeftToRight;
      reader.update();
      await tester.pumpAndSettle();
      reader.imageViewController!.handleDoubleTap(start);
      await tester.pumpAndSettle();
      await pull(const Offset(0, 150));
      expect(count(), 0);
      expect(tester.takeException(), isNull);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  for (final grouped in [false, true]) {
    testWidgets(
      'reader chapters expose download selection and bookmark navigation (grouped=$grouped)',
      (tester) async {
        final fixture = await _createFixture(tester, grouped: grouped);
        fixture.histories.addHistory(
          fixture.makeHistory(ep: 1, page: 1, group: grouped ? 1 : null),
        );
        final favorite = ImageFavoritesComic(
          fixture.comicId,
          [],
          'Comic',
          fixture.sourceKey,
          [],
          [],
          DateTime(2026),
          '',
          {},
          '',
          4,
        );
        favorite.toggleImageFavorite(
          ImageFavorite(
            3,
            fixture.imageUrls[2],
            false,
            fixture.details.chapters!.ids.elementAt(1),
            fixture.comicId,
            2,
            fixture.sourceKey,
            fixture.details.chapters!.titles.elementAt(1),
          ),
          firstImageKey: fixture.imageUrls.first,
          chapterPageCount: 4,
        );
        ImageFavoriteManager().addOrUpdateOrDelete(favorite);
        await tester.runAsync(() async {
          final chapterId = fixture.details.chapters!.ids.elementAt(1);
          final directory = Directory(
            '${LocalManager().path}/bookmark-fixture/$chapterId',
          )..createSync(recursive: true);
          for (var index = 0; index < fixture.imageUrls.length; index++) {
            File(
              fixture.imageUrls[index].substring(7),
            ).copySync('${directory.path}/${index + 1}.png');
          }
          await LocalManager().add(
            LocalComic(
              id: fixture.comicId,
              title: 'Comic',
              subtitle: '',
              tags: [],
              directory: 'bookmark-fixture',
              chapters: fixture.details.chapters,
              cover: '',
              comicType: fixture.type,
              downloadedChapters: [chapterId],
              createdAt: DateTime(2026),
            ),
          );
        });
        await tester.pumpWidget(fixture.page);
        await _waitForText(tester, 'Continue');
        await tester.tap(find.text('Continue'));
        final reader = await _waitForReaderRoute(tester);
        await _waitForReader(tester, reader, 1);
        await tester.pumpAndSettle();
        tester
            .state<ReaderScaffoldState>(find.byType(ReaderScaffold))
            .openOrClose();
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithIcon(IconButton, Icons.library_books));
        await tester.pumpAndSettle();
        expect(find.byType(ReaderChaptersView), findsOneWidget);
        final fab = find.byType(FloatingActionButton);
        final panel = tester.getRect(find.byType(ReaderChaptersView));
        expect(tester.getCenter(fab).dx, greaterThan(panel.center.dx));
        await tester.tap(fab);
        await _waitForText(tester, 'Download Selected');
        await tester.pumpAndSettle();
        expect(find.text('Download Selected'), findsOneWidget);
        expect(
          find.byType(CheckboxListTile),
          findsNWidgets(fixture.details.chapters!.length),
        );
        Navigator.of(tester.element(find.text('Download Selected'))).pop();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Bookmarks'));
        await tester.pumpAndSettle();
        final bookmarks = find.descendant(
          of: find.byType(ReaderChaptersView),
          matching: find.text('P3'),
        );
        expect(bookmarks, findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(ReaderChaptersView),
            matching: find.text('P1'),
          ),
          findsNothing,
        );
        await tester.drag(find.byType(TabBarView), const Offset(350, 0));
        await tester.pumpAndSettle();
        expect(fab, findsOneWidget);
        await tester.tap(find.text('Bookmarks'));
        await tester.pumpAndSettle();
        await tester.tap(bookmarks);
        await _waitForReader(tester, reader, 3);
        expect(reader.chapter, 2);
        expect(find.byType(Reader), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _popReader(tester, fixture);
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets(
    'chapterless local comic exposes bookmarks on a narrow screen',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
      );
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final local = LocalComic(
        id: 'local-bookmarks',
        title: 'Imported comic',
        subtitle: '',
        tags: [],
        directory: File(fixture.imageUrls.first.substring(7)).parent.path,
        chapters: null,
        cover: '',
        comicType: ComicType.local,
        downloadedChapters: [],
        createdAt: DateTime(2026),
      );
      await tester.runAsync(() => LocalManager().add(local));
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      unawaited(
        App.rootNavigatorKey.currentState!.push(
          MaterialPageRoute<void>(
            builder: (context) => Reader(
              type: ComicType.local,
              cid: local.id,
              name: local.title,
              chapters: null,
              history: History.fromModel(model: local, ep: 1, page: 1),
              initialPage: 1,
              initialChapter: 1,
              author: '',
              tags: [],
            ),
          ),
        ),
      );
      final reader = await _waitForReaderRoute(tester);
      await _waitForReader(tester, reader, 1);
      await tester.pumpAndSettle();
      final scaffold = tester.state<ReaderScaffoldState>(
        find.byType(ReaderScaffold),
      );
      scaffold.openOrClose();
      await tester.pumpAndSettle();
      await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
      await tester.tap(find.widgetWithIcon(IconButton, Icons.favorite_border));
      await tester.pumpAndSettle();
      await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
      expect(
        ImageFavoriteManager().find(local.id, 'local')!.bookmarks.single.page,
        1,
      );
      await tester.tap(find.widgetWithIcon(IconButton, Icons.library_books));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(ReaderChaptersView),
          matching: find.text('Full comic'),
        ),
        findsOneWidget,
      );
      final tabs = tester.widget<TabBar>(find.byType(TabBar));
      expect(
        tabs.indicatorColor,
        Theme.of(
          tester.element(find.byType(ReaderChaptersView)),
        ).colorScheme.primary,
      );
      await tester.tap(find.text('Bookmarks'));
      await tester.pumpAndSettle();
      final target = find.descendant(
        of: find.byType(ReaderChaptersView),
        matching: find.text('P1'),
      );
      expect(target, findsOneWidget);
      await tester.tap(target);
      await _waitForReader(tester, reader, 1);
      expect(reader.chapter, 1);
      await tester.pumpAndSettle();
      expect(find.byType(ReaderChaptersView), findsNothing);
      expect(tester.takeException(), isNull);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  for (final nested in [false, true]) {
    testWidgets(
      'covered details defer page refreshes until visible (nested=$nested)',
      (tester) async {
        final fixture = await _createFixture(tester, grouped: false);
        fixture.histories.addHistory(fixture.makeHistory(ep: 1, page: 1));
        final page = fixture.page as MaterialApp;
        await tester.pumpWidget(
          nested
              ? MaterialApp(
                  navigatorKey: App.rootNavigatorKey,
                  builder: page.builder,
                  home: Navigator(
                    onGenerateRoute: (_) =>
                        AppPageRoute<void>(builder: (_) => page.home!),
                  ),
                )
              : page,
        );
        await _waitForText(tester, 'P1');
        await tester.tap(find.text('Continue'));
        final reader = await _waitForReaderRoute(tester);
        await _waitForReader(tester, reader, 1);
        await tester.pumpAndSettle();
        final chapters = find.byType(ComicChaptersView, skipOffstage: false);
        final before = tester.widget<ComicChaptersView>(chapters);
        expect(chapters, findsOneWidget);

        for (final page in [2, 3, 4]) {
          reader.setPage(page, source: ReadingNavigationSource.userForward);
          await tester.pump();
          expect(tester.widget<ComicChaptersView>(chapters), same(before));
        }
        await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
        await tester.pump();
        expect(tester.widget<ComicChaptersView>(chapters), same(before));

        final history = reader.history!;
        await _popReader(tester, fixture);
        expect(tester.widget<ComicChaptersView>(chapters), isNot(same(before)));
        expect(find.textContaining('P4'), findsOneWidget);
        fixture.histories.recordReadingProgress(
          history,
          position: const ReadingPosition(ep: 1, page: 3, chapterId: 'c1'),
          source: ReadingNavigationSource.userBackward,
          commandId: 'visible-backward',
          catalog: fixture.readingCatalog,
        );
        await tester.pump();
        expect(find.textContaining('P3'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets(
    'gallery midpoint updates page text without rebuilding hidden controls',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        withChapterComments: true,
      );
      appdata.settings['showPageNumberInReader'] = true;
      fixture.histories.addHistory(fixture.makeHistory(ep: 1, page: 1));
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await _waitForReader(tester, reader, 1);
      await tester.pumpAndSettle();
      final scaffold = tester.state<ReaderScaffoldState>(
        find.byType(ReaderScaffold),
      );
      final slider = find.byType(CustomSlider);
      final brightness = find.byType(ReaderBrightnessOverlay);
      final top = find.descendant(
        of: find.byType(ReaderScaffold),
        matching: find.byType(MenuButton),
      );
      final sliderBefore = tester.widget<CustomSlider>(slider);
      final brightnessBefore = tester.widget(brightness);
      final topBefore = tester.widget(top);
      final gallery = find.byType(PageView);
      final width = tester.getSize(gallery).width;
      // Start an accepted page drag, independently of PhotoView's zoom arena.
      // This still emits the real drag notifications and midpoint callback.
      final drag = tester
          .widget<PageView>(gallery)
          .controller!
          .position
          .drag(DragStartDetails(), () {});
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(-width * 0.35, 0),
          primaryDelta: -width * 0.35,
        ),
      );
      await tester.pump();
      expect(reader.page, 1);
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(-width * 0.3, 0),
          primaryDelta: -width * 0.3,
        ),
      );
      await tester.pump();
      expect(reader.page, 2);
      await tester.pump();
      expect(find.textContaining('2/4'), findsNWidgets(2));
      expect(tester.widget<CustomSlider>(slider), same(sliderBefore));
      expect(tester.widget(brightness), same(brightnessBefore));
      expect(tester.widget(top), same(topBefore));
      drag.end(DragEndDetails(primaryVelocity: 0));
      await tester.pumpAndSettle();

      scaffold.openOrClose();
      await tester.pumpAndSettle();
      expect(tester.widget<CustomSlider>(slider).value, 2);
      reader.imageViewController!.toPage(3);
      await tester.pumpAndSettle();
      expect(reader.page, 3);
      expect(find.textContaining('3/4'), findsNWidgets(2));
      expect(tester.widget<CustomSlider>(slider).value, 3);

      reader.imageViewController!.toPage(5);
      await tester.pumpAndSettle();
      expect(reader.isOnChapterCommentsPage, isTrue);
      expect(find.byType(ReaderBrightnessOverlay), findsNothing);
      expect(find.textContaining('/4'), findsNothing);
      expect(tester.widget<CustomSlider>(slider).value, 4);
      reader.imageViewController!.toPage(4);
      await tester.pumpAndSettle();
      expect(reader.isOnChapterCommentsPage, isFalse);
      expect(find.byType(ReaderBrightnessOverlay), findsOneWidget);
      expect(find.textContaining('4/4'), findsNWidgets(2));

      reader.toNextChapter();
      await _waitForReader(tester, reader, 1);
      await tester.pumpAndSettle();
      expect(reader.chapter, 2);
      expect(find.text('Chapter Two'), findsOneWidget);
      expect(tester.widget<CustomSlider>(slider).value, 1);
      expect(tester.takeException(), isNull);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  for (final grouped in [false, true]) {
    testWidgets(
      grouped
          ? 'details page continues to imported grouped history'
          : 'details page continues to imported flat history',
      (tester) async {
        final fixture = await _createFixture(tester, grouped: grouped);
        if (!grouped) {
          fixture.histories.addHistory(
            fixture.makeHistory(ep: 1, page: 1, group: null),
          );
        }
        await tester.pumpWidget(fixture.page);
        await _waitForText(tester, grouped ? 'Read' : 'P1');
        if (grouped) {
          expect(find.text('Continue'), findsNothing);
        }

        final targetEp = grouped ? 1 : 2;
        final targetPage = grouped ? 1 : 3;
        final targetGroup = grouped ? 2 : null;
        fixture.histories.applySyncRecords(
          _syncRecords(
            fixture,
            ep: targetEp,
            page: targetPage,
            group: targetGroup,
            reread: grouped,
          ),
        );
        await tester.pump();
        expect(find.textContaining('P$targetPage'), findsOneWidget);
        if (grouped) {
          expect(find.textContaining('Group Two Chapter A'), findsOneWidget);
        }
        expect(find.text('Continue'), findsOneWidget);

        await tester.tap(find.text('Continue'));
        final reader = await _waitForReaderRoute(tester);
        final expectedChapter = grouped ? 3 : 2;
        expect(reader.chapter, expectedChapter);
        expect(reader.pageValue, targetPage);
        expect(reader.history!.ep, targetEp);
        expect(reader.history!.page, targetPage);
        expect(reader.history!.group, targetGroup);
        expect(reader.history!.resumePosition?.ep, targetEp);
        expect(reader.history!.resumePosition?.page, targetPage);
        expect(reader.history!.resumePosition?.group, targetGroup);

        await _waitForReader(tester, reader, targetPage);
        expect(reader.images, fixture.imageUrls);
        expect(_visibleReaderPage(targetPage), findsWidgets);
        expect(fixture.requestedChapterIds.last, grouped ? 'g2a' : 'c2');

        await tester.pump(const Duration(seconds: 2));
        await _pumpAsyncWork(tester, fixture.histories.waitForAsyncWrites());
        final persistedRecords = await _pumpAsyncWork(
          tester,
          fixture.histories.exportSyncRecords(),
        );
        final persistedHistoryRecord =
            persistedRecords[syncRecordKey('history', [
              fixture.comicId,
              fixture.type.value,
            ])]!;
        expect(persistedHistoryRecord.containsKey('progress'), isFalse);
        final persistedProgress = ReadingProgress.fromJson(
          persistedHistoryRecord['readingProgress'],
        );
        expect(persistedProgress.resumePosition?.ep, targetEp);
        expect(persistedProgress.resumePosition?.page, targetPage);
        expect(persistedProgress.resumePosition?.group, targetGroup);
        if (grouped) {
          expect(persistedProgress.activeRoundId, _testRoundId);
          expect(persistedProgress.maximumPositions.single.page, 3);
        }
      },
      skip: !isSqliteAvailable(),
    );
  }
  testWidgets(
    'loaded reordered directory rebases saved chapter before continue',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        reordered: true,
      );
      final originalCatalog = ReadingCatalog(const [
        ReadingChapter(id: 'c1', ep: 1),
        ReadingChapter(id: 'c2', ep: 2),
      ]);
      final saved = fixture.makeHistory(ep: 2, page: 3)
        ..readingProgress = ReadingProgress.seed(
          const ReadingPosition(ep: 2, page: 3, chapterId: 'c2'),
          catalog: originalCatalog,
          time: 1700000000000,
        );
      fixture.histories.addHistory(saved);

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      final normalized = fixture.histories.find(fixture.comicId, fixture.type)!;
      expect(normalized.resumePosition?.chapterId, 'c2');
      expect(normalized.resumePosition?.ep, 1);

      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      expect(reader.chapter, 1);
      expect(reader.pageValue, 3);
      await _waitForReader(tester, reader, 3);
      expect(fixture.requestedChapterIds.last, 'c2');
      expect(
        find.text(
          'Saved reading position is ambiguous. Select a chapter to continue.',
        ),
        findsNothing,
      );
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'loaded reordered directory joins same-round reread after mapping candidates',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        reordered: true,
        includeThirdChapter: true,
      );
      final originalCatalog = ReadingCatalog(const [
        ReadingChapter(id: 'c1', ep: 1),
        ReadingChapter(id: 'c2', ep: 2),
        ReadingChapter(id: 'c3', ep: 3),
      ]);
      final firstCandidate =
          ReadingProgress.seed(
            const ReadingPosition(ep: 3, page: 1, chapterId: 'c3'),
            catalog: originalCatalog,
          ).record(
            const ReadingPosition(ep: 1, page: 1, chapterId: 'c1'),
            source: ReadingNavigationSource.userBackward,
            newRoundId: _testRoundId,
            catalog: originalCatalog,
          );
      final secondCandidate = firstCandidate
          .record(
            const ReadingPosition(ep: 2, page: 9, chapterId: 'c2'),
            source: ReadingNavigationSource.userForward,
            sessionRoundId: _testRoundId,
            catalog: originalCatalog,
          )
          .rebaseCatalog(fixture.readingCatalog);
      final joinedCandidates = firstCandidate.merge(secondCandidate);
      expect(joinedCandidates.hasOrderConflict, isTrue);
      fixture.histories.addHistory(
        fixture.makeHistory(ep: 3, page: 1)..readingProgress = joinedCandidates,
      );

      var resolvedCandidates = false;
      configureHistoryReadingProgressCatalogResolver((
        recordKey,
        catalog,
      ) async {
        if (resolvedCandidates) return false;
        final progress = firstCandidate
            .normalizeForCatalog(catalog)!
            .merge(secondCandidate.normalizeForCatalog(catalog)!);
        fixture.histories.remove(fixture.comicId, fixture.type);
        fixture.histories.addHistory(
          fixture.makeHistory(ep: 3, page: 1)..readingProgress = progress,
        );
        resolvedCandidates = true;
        return true;
      });
      addTearDown(() => configureHistoryReadingProgressCatalogResolver(null));

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      expect(reader.chapter, 2);
      expect(reader.pageValue, 1);
      expect(
        reader.history!.resumePosition,
        const ReadingPosition(ep: 2, page: 1, chapterId: 'c1'),
      );
      expect(reader.history!.activeRereadId, _testRoundId);
      expect(reader.history!.readingProgress!.maximumPositions, const [
        ReadingPosition(ep: 3, page: 1, chapterId: 'c3'),
      ]);
      await _waitForReader(tester, reader, 1);
      expect(fixture.requestedChapterIds.last, 'c1');
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'duplicate chapter identity still requires an explicit chapter choice',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: true,
        duplicateChapterId: true,
      );
      final saved = fixture.makeHistory(ep: 1, page: 2)
        ..readingProgress = ReadingProgress.seed(
          const ReadingPosition(ep: 1, page: 2, chapterId: 'duplicate-chapter'),
        );
      fixture.histories.addHistory(saved);

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await _waitForText(
        tester,
        'Saved reading position is ambiguous. Select a chapter to continue.',
      );
      expect(fixture.requestedChapterIds, isEmpty);
      expect(reader.images, isNull);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'duplicate chapter IDs resume when the saved group uniquely identifies one',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: true,
        duplicateChapterId: true,
      );
      final saved = fixture.makeHistory(ep: 1, page: 2, group: 2)
        ..readingProgress = ReadingProgress.seed(
          const ReadingPosition(
            ep: 1,
            page: 2,
            group: 2,
            chapterId: 'duplicate-chapter',
          ),
        );
      fixture.histories.addHistory(saved);

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      expect(reader.chapter, 3);
      expect(reader.pageValue, 2);
      await _waitForReader(tester, reader, 2);
      expect(fixture.requestedChapterIds.last, 'duplicate-chapter');
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'explicit chapter and thumbnail selections do not inherit synced group progress',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: true);
      fixture.histories.addHistory(
        fixture.makeHistory(ep: 1, page: 1, group: 1),
      );
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'P1');

      void importCurrentPosition() {
        fixture.histories.applySyncRecords(
          _syncRecords(fixture, ep: 1, page: 4, group: 2),
        );
      }

      importCurrentPosition();
      await tester.pump();
      expect(find.textContaining('P4'), findsOneWidget);

      final chapter = find.text('Group One Chapter B');
      await _scrollUntilVisible(tester, chapter);
      await tester.tap(chapter);
      final selectedChapterReader = await _waitForReaderRoute(tester);
      expect(selectedChapterReader.chapter, 2);
      expect(selectedChapterReader.pageValue, 1);
      await _waitForReader(tester, selectedChapterReader, 1);
      expect(fixture.requestedChapterIds.last, 'g1b');
      expect(_visibleReaderPage(1), findsWidgets);

      await _popReader(tester, fixture);
      final groupTwoTab = find.text('Group Two').first;
      await _scrollUntilVisible(tester, groupTwoTab);
      await tester.tap(groupTwoTab);
      await tester.pumpAndSettle();
      final groupTwoChapter = find.text('Group Two Chapter B');
      await _scrollUntilVisible(tester, groupTwoChapter);
      await tester.tap(groupTwoChapter);
      final selectedGroupTwoReader = await _waitForReaderRoute(tester);
      expect(selectedGroupTwoReader.chapter, 4);
      expect(selectedGroupTwoReader.pageValue, 1);
      await _waitForReader(tester, selectedGroupTwoReader, 1);
      expect(fixture.requestedChapterIds.last, 'g2b');
      expect(_visibleReaderPage(1), findsWidgets);

      await _popReader(tester, fixture);
      importCurrentPosition();
      await tester.pump();

      final preview = find.byType(ComicThumbnails);
      await _scrollUntilVisible(tester, preview);
      final secondThumbnail = find
          .descendant(of: preview, matching: find.byType(ClickInkWell))
          .at(1);
      await tester.ensureVisible(secondThumbnail);
      await tester.tap(secondThumbnail);
      final selectedPageReader = await _waitForReaderRoute(tester);
      expect(selectedPageReader.chapter, 1);
      expect(selectedPageReader.pageValue, 2);
      await _waitForReader(tester, selectedPageReader, 2);
      expect(fixture.requestedChapterIds.last, 'g1a');
      expect(_visibleReaderPage(2), findsWidgets);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'explicit target stays open while catalog resolution waits and fails',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      final saved = fixture.makeHistory(ep: 1, page: 1);
      fixture.histories.addHistory(saved);
      final resolverStarted = Completer<void>();
      final finishResolver = Completer<void>();
      configureHistoryReadingProgressCatalogResolver((
        recordKey,
        catalog,
      ) async {
        resolverStarted.complete();
        await finishResolver.future;
        throw StateError('catalog commit failed');
      });
      addTearDown(() => configureHistoryReadingProgressCatalogResolver(null));

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (context, child) => WindowFrame(child!),
          home: Reader(
            type: fixture.type,
            cid: fixture.comicId,
            name: fixture.details.title,
            chapters: fixture.details.chapters,
            history: saved,
            initialChapter: 2,
            initialPage: 3,
            initialNavigationSource: ReadingNavigationSource.userSeek,
            author: fixture.details.subTitle ?? '',
            tags: fixture.details.plainTags,
          ),
        ),
      );
      await resolverStarted.future;
      final reader = tester.state<ReaderState>(find.byType(Reader));
      expect(reader.chapter, 2);
      expect(reader.pageValue, 3);
      await _waitForReader(tester, reader, 3);
      expect(fixture.requestedChapterIds.last, 'c2');

      reader.toChapter(1, source: ReadingNavigationSource.userSeek);
      await _waitForReader(tester, reader, 1);
      expect(reader.chapter, 1);
      finishResolver.complete();
      await tester.pump();
      expect(reader.chapter, 1);
      expect(fixture.requestedChapterIds.last, 'c1');
      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
      await tester.pump();
    },
    skip: !isSqliteAvailable(),
  );
  testWidgets(
    'Read starts at the beginning when the comic has no saved history',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      expect(find.text('Continue'), findsNothing);

      await tester.tap(find.text('Read'));
      final reader = await _waitForReaderRoute(tester);
      expect(reader.chapter, 1);
      expect(reader.pageValue, 1);
      await _waitForReader(tester, reader, 1);
      expect(fixture.requestedChapterIds.last, 'c1');
      expect(_visibleReaderPage(1), findsWidgets);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'layout changes retain the visible source image without rereading',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      fixture.histories.applySyncRecords(
        _syncRecords(fixture, ep: 2, page: 2, group: null),
      );
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await _waitForReader(tester, reader, 2);
      expect(_visibleReaderPage(2), findsWidgets);

      appdata.settings['showSingleImageOnFirstPage'] = false;
      appdata.settings['readerScreenPicNumberForPortrait'] = 2;
      appdata.settings['readerScreenPicNumberForLandscape'] = 2;
      reader.update();
      await tester.pumpAndSettle();
      appdata.settings['showSingleImageOnFirstPage'] = true;
      reader.update();
      await tester.pumpAndSettle();
      appdata.settings['readerScreenPicNumberForPortrait'] = 1;
      appdata.settings['readerScreenPicNumberForLandscape'] = 1;
      reader.update();
      await tester.pumpAndSettle();
      await _waitForReader(tester, reader, 2);
      expect(_visibleReaderPage(2), findsWidgets);
      final records = await _pumpAsyncWork(
        tester,
        fixture.histories.exportSyncRecords(),
      );
      final state = ReadingProgress.fromJson(
        records[syncRecordKey('history', [
          fixture.comicId,
          fixture.type.value,
        ])]!['readingProgress'],
      );
      expect(state.maximumPositions.single.page, 2);
      expect(state.resumePosition?.page, 2);
      expect(state.activeRoundId, isNull);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'unmapped progress prompts for a real chapter selection before reading',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      final records = _syncRecords(fixture, ep: 2, page: 2, group: null);
      final key = syncRecordKey('history', [
        fixture.comicId,
        fixture.type.value,
      ]);
      final known = ReadingProgress.fromJson(records[key]!['readingProgress']);
      final unresolved = known.merge(
        ReadingProgress.seed(
          const ReadingPosition(ep: 2, page: 4, chapterId: 'removed-chapter'),
        ),
      );
      expect(unresolved.hasOrderConflict, isTrue);
      records[key]!['readingProgress'] = unresolved.toJson();
      fixture.histories.applySyncRecords(records);
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await _waitForText(
        tester,
        'Saved reading position is ambiguous. Select a chapter to continue.',
      );
      expect(fixture.requestedChapterIds, isEmpty);
      await tester.tap(find.text(fixture.details.chapters!.allChapters['c2']!));
      await _waitForReader(tester, reader, 1);
      expect(fixture.requestedChapterIds.last, 'c2');
      expect(_visibleReaderPage(1), findsWidgets);
      expect(
        fixture.histories
            .find(fixture.comicId, fixture.type)!
            .readingProgress!
            .maximumPositions
            .any((position) => position.chapterId == 'removed-chapter'),
        isTrue,
      );
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'chapterless comic requires an explicit choice for unmappable history',
    (tester) async {
      final fixture = await _createFixture(
        tester,
        grouped: false,
        chapterless: true,
      );
      final unmappableProgress = ReadingProgress.seed(
        const ReadingPosition(ep: 2, page: 2),
      );
      fixture.histories.addHistory(
        fixture.makeHistory(ep: 1, page: 4)
          ..readingProgress = unmappableProgress,
      );

      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Continue');
      await tester.tap(find.text('Continue'));
      final reader = await _waitForReaderRoute(tester);
      await tester.pump();
      expect(find.byType(ListTile), findsOneWidget);
      expect(reader.images, isNull);
      expect(fixture.requestedChapterIds, isEmpty);
      await tester.tap(find.widgetWithText(ListTile, fixture.details.title));
      await _waitForReader(tester, reader, 1);
      expect(fixture.requestedChapterIds, ['single']);
      await _popReader(tester, fixture);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'rescrape metadata action is only visible for cloud webdav comics',
    (tester) async {
      final fixture = await _createFixture(tester, grouped: false);
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      expect(find.text('Rescrape metadata'), findsNothing);
      expect(find.text('Replace cover'), findsNothing);
      expect(find.text('Restore default cover'), findsNothing);
    },
    skip: !isSqliteAvailable(),
  );

  testWidgets(
    'rescrape metadata action handles not connected, no-match, cancellation and matched retry',
    (tester) async {
      registerShowMessageHandler((context, message) {
        showToast(context: context, message: message);
      });
      late _ComicDetailsFixture fixture;
      fixture = await _createFixture(
        tester,
        grouped: false,
        sourceKey: RemoteLibrarySource.sourceKey,
        loadComicDetails: (id) async {
          final result = await RemoteLibrarySource.loadComicInfo(id);
          if (result.error) return result;
          return Res(
            ComicDetails.fromJson({
              ...result.data.toJson(),
              'cover': fixture.imageUrls.first,
            }),
          );
        },
      );
      final ops = _MetadataRetryOps();
      await runWidgetIo(tester, RemoteLibrarySource.resetCacheForTesting);
      RemoteLibrarySource.ops = ops;
      appdata.settings['webdavComicLibrary'] = [
        'https://example.com/dav',
        'user',
        'pass',
      ];
      appdata.settings['webdavComicLibraryPath'] = '/manga/';
      var attempts = 0;
      RemoteLibrarySource.configureMetadataScraper((_) async {
        attempts++;
        return null;
      }, isEnabled: () => false);
      addTearDown(() async {
        RemoteLibrarySource.configureMetadataScraper(null);
        RemoteLibrarySource.resetOps();
        await runWidgetIo(tester, RemoteLibrarySource.resetCacheForTesting);
      });

      // 1. Bangumi not connected -> warns user
      appdata.settings['bangumiAccessToken'] = '';
      appdata.settings['bangumiUsername'] = '';

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (context, child) => OverlayWidget(WindowFrame(child!)),
          home: ComicPage(id: fixture.comicId, sourceKey: fixture.sourceKey),
        ),
      );
      await _waitForText(tester, 'Read');

      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();

      expect(find.text('Rescrape metadata'), findsOneWidget);
      await tester.tap(find.text('Rescrape metadata'));
      await tester.pumpAndSettle();

      expect(find.text('Connect Bangumi in Settings first'), findsOneWidget);
      expect(attempts, 0);

      // Connect Bangumi
      appdata.settings['bangumiAccessToken'] = 'test-token';
      appdata.settings['bangumiUsername'] = 'test-user';

      // 2. No match found

      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Rescrape metadata'));
      await _waitForText(tester, 'No match found');
      expect(attempts, 1);
      expect(ops.metadata, isNull);

      // 取消后即使刮削器还没返回，也可以重新发起匹配。
      final started = Completer<void>();
      final pending = Completer<ComicMetaData?>();
      RemoteLibrarySource.configureMetadataScraper((_) {
        attempts++;
        started.complete();
        return pending.future;
      }, isEnabled: () => false);
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rescrape metadata'));
      await _waitForText(tester, 'Rescraping metadata...');
      await _pumpAsyncWork(tester, started.future);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Rescraping metadata...'), findsNothing);
      expect(ops.metadata, isNull);

      final retryStarted = Completer<void>();
      final retry = Completer<void>();
      RemoteLibrarySource.configureMetadataScraper((_) async {
        attempts++;
        retryStarted.complete();
        await retry.future;
        return const ComicMetaData(
          title: 'Scraped WebDAV Title',
          author: 'Scraped Author',
          description: 'Scraped Bangumi description',
          tags: [],
        );
      }, isEnabled: () => false);

      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Rescrape metadata'));
      await _waitForText(tester, 'Rescraping metadata...');
      await _pumpAsyncWork(tester, retryStarted.future);
      pending.complete(
        const ComicMetaData(title: 'Late', author: '', tags: []),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(ops.metadata, isNull);
      expect(find.text('Rescraping metadata...'), findsOneWidget);
      retry.complete();
      await _waitForText(tester, 'Scraped Bangumi description');

      expect(
        find.widgetWithText(SelectableText, 'Scraped WebDAV Title'),
        findsOneWidget,
      );
      expect(find.text('Scraped Bangumi description'), findsOneWidget);
      expect(attempts, 3);
      expect(jsonDecode(ops.metadata!)['title'], 'Scraped WebDAV Title');
      await _pumpAsyncWork(tester, RemoteLibrarySource.resetCacheForTesting());
    },
    skip: !isSqliteAvailable(),
  );

  for (final mode in [
    ComicTileDisplayMode.detailed,
    ComicTileDisplayMode.gallery,
    null,
  ]) {
    testWidgets('列表、加载态和详情复用网站封面解码键（${mode?.name ?? 'simple'}）', (
      tester,
    ) async {
      final detailsResult = Completer<Res<ComicDetails>>();
      var loads = 0;
      final fixture = await _createFixture(
        tester,
        grouped: false,
        loadComicDetails: (_) {
          loads++;
          return detailsResult.future;
        },
      );
      const listCover = 'https://cover.test/list.png';
      final item = Comic.fromJson({
        'id': fixture.comicId,
        'title': fixture.details.title,
        'cover': listCover,
      }, fixture.sourceKey);
      ImageProvider coverForTile(Comic comic) => CachedImageProvider(
        comic.cover,
        sourceKey: comic.sourceKey,
        cid: comic.id,
      );
      configureComicWidgets(
        tileImageProviderResolver: coverForTile,
        openDetails: (context, comic, heroID) {
          unawaited(openComic(context, comic, read: false, heroID: heroID));
        },
      );
      addTearDown(() => configureComicWidgets());
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await runWidgetIo(tester, () async {
          await ImageDownloader.debugFlushImageCacheWrites();
          await CacheManager.resetForTesting();
        });
      });
      await runWidgetIo(tester, () async {
        await CacheManager.resetForTesting();
        CacheManager.debugDisableInitialScan = true;
        await CacheManager().writeCache(
          '$listCover@${fixture.sourceKey}@${fixture.comicId}',
          img.encodePng(img.Image(width: 960, height: 1440)),
        );
      });
      await tester.pumpWidget(
        fixture.withHome(
          Scaffold(
            body: Center(
              child: SizedBox(
                width: 240,
                height: 160,
                child: mode == null
                    ? SimpleComicTile(comic: item, heroID: 42)
                    : ComicTile(comic: item, displayMode: mode, heroID: 42),
              ),
            ),
          ),
        ),
      );
      final cover = _cachedCoverWithUrl(listCover);
      final tileImage =
          tester.widget<AnimatedImage>(cover).image as ResizeImage;
      final tileKey = await tileImage.obtainKey(ImageConfiguration.empty);
      expect(
        tileImage.width,
        comicCoverCacheWidth(tester.view.devicePixelRatio),
      );
      final tileStream = tileImage.resolve(ImageConfiguration.empty);
      final tileDecoded = Completer<int>();
      final listener = ImageStreamListener((info, _) {
        final width = info.image.width;
        info.dispose();
        if (!tileDecoded.isCompleted) tileDecoded.complete(width);
      }, onError: tileDecoded.completeError);
      tileStream.addListener(listener);
      try {
        expect(
          await _pumpAsyncWork(tester, tileDecoded.future),
          tileImage.width,
        );
      } finally {
        tileStream.removeListener(listener);
      }

      await tester.tap(
        find.ancestor(
          of: cover,
          matching: find.byType(
            mode == null ? AnimatedTapRegion : ClickInkWell,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(loads, 1);
      expect(find.byType(CircularProgressIndicator), findsWidgets);
      final page = find.byType(ComicPage);
      final loadingHero = tester.widget<Hero>(
        find.descendant(
          of: page,
          matching: find.byWidgetPredicate(
            (widget) => widget is Hero && widget.tag == 'cover42',
          ),
        ),
      );
      final loadingCover =
          (loadingHero.child as Container).child as AnimatedImage;
      expect(
        await loadingCover.image.obtainKey(ImageConfiguration.empty),
        tileKey,
      );
      expect(
        loadingCover.image.resolve(ImageConfiguration.empty).completer,
        same(tileStream.completer),
      );

      detailsResult.complete(Res(fixture.details));
      await tester.pump();
      final state = tester.state<LoadingState<ComicPage, ComicDetails>>(
        find.byType(ComicPage),
      );
      expect(state.data, isNotNull);
      expect(state.isLoading, isTrue);
      expect(find.text('Read'), findsNothing);
      await tester.pump(const Duration(milliseconds: 250));
      await _waitForText(tester, 'Read');

      final targetCover = find.descendant(of: page, matching: cover);
      final detailsImage = tester.widget<AnimatedImage>(targetCover).image;
      expect(await detailsImage.obtainKey(ImageConfiguration.empty), tileKey);
      expect(
        detailsImage.resolve(ImageConfiguration.empty).completer,
        same(tileStream.completer),
      );
      await tester.tap(
        find.ancestor(
          of: targetCover,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is GestureDetector &&
                widget.onTap != null &&
                widget.onLongPress != null,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(ComicCoverViewer), findsOneWidget);
      expect(
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider,
        coverForTile(item),
      );
      expect(
        await _decodedImageSize(tester, coverForTile(item)),
        const Size(960, 1440),
      );
    }, skip: !isSqliteAvailable());
  }

  testWidgets('480×270 的详情加载占位可滚动并限制长标题', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 270);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final result = Completer<Res<ComicDetails>>();
    final fixture = await _createFixture(
      tester,
      grouped: false,
      loadComicDetails: (_) => result.future,
    );
    final title = List.filled(20, '很长的漫画标题').join(' ');
    await tester.pumpWidget(
      fixture.withHome(
        ComicPage(
          id: fixture.comicId,
          sourceKey: fixture.sourceKey,
          title: title,
          cover: fixture.imageUrls.first,
        ),
      ),
    );
    await tester.pump();
    expect(tester.widget<Text>(find.text(title)).maxLines, 3);
    final scroll = find.byType(SingleChildScrollView);
    expect(scroll, findsOneWidget);
    await tester.drag(scroll, const Offset(0, -125));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    result.complete(Res(fixture.details));
    await tester.pump();
  }, skip: !isSqliteAvailable());

  testWidgets('低 DPR 宽屏的竖封面从预览到原图保持绘制矩形', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final provider = _GatedCoverImage(
      img.encodePng(img.Image(width: 960, height: 1440)),
    );
    addTearDown(() {
      if (!provider.fullImage.isCompleted) provider.fullImage.complete();
    });
    final thumbnail = CancellableResizeImage(provider, width: 320);
    expect(await _decodedImageSize(tester, thumbnail), const Size(320, 480));

    await tester.pumpWidget(
      MaterialApp(
        home: ComicCoverViewer(
          imageProvider: provider,
          title: 'Portrait',
          heroTag: 'portrait-cover',
        ),
      ),
    );
    await tester.pump();
    final preview = _rawCoverWithWidth(320);
    expect(preview, findsOneWidget);
    final before = _paintedImageRect(tester, preview);
    expect(before, const Rect.fromLTWH(300, 0, 400, 600));
    provider.fullImage.complete();
    expect(await _decodedImageSize(tester, provider), const Size(960, 1440));
    await tester.pumpAndSettle();
    final after = _paintedImageRect(tester, _rawCoverWithWidth(960));
    expect(after.left, closeTo(before.left, 0.1));
    expect(after.top, closeTo(before.top, 0.1));
    expect(after.size.width, closeTo(before.size.width, 0.1));
    expect(after.size.height, closeTo(before.size.height, 0.1));
  });

  testWidgets('本地详情优先使用本地相对路径封面', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    final local = LocalComic(
      id: 'local-cover',
      title: 'Local cover comic',
      subtitle: '',
      tags: const [],
      directory: File(fixture.imageUrls.first.substring(7)).parent.path,
      chapters: null,
      cover: 'page-1.png',
      comicType: ComicType.local,
      downloadedChapters: const [],
      createdAt: DateTime(2026),
    );
    await runWidgetIo(tester, () => LocalManager().add(local));
    await tester.pumpWidget(
      fixture.withHome(
        ComicPage(
          id: local.id,
          sourceKey: local.sourceKey,
          cover: 'https://cover.test/list.png',
        ),
      ),
    );
    await _waitForText(tester, 'Read');
    final cover = find.byWidgetPredicate(
      (widget) =>
          widget is AnimatedImage &&
          widget.image is ResizeImage &&
          (widget.image as ResizeImage).imageProvider
              is LocalComicImageProvider,
    );
    expect(cover, findsOneWidget);
    final resized = tester.widget<AnimatedImage>(cover).image as ResizeImage;
    final provider = resized.imageProvider as LocalComicImageProvider;
    expect(
      provider,
      same(LocalManager().findIndexedCover(local.id, local.comicType)),
    );
  }, skip: !isSqliteAvailable());

  testWidgets('历史卡片在移除和重下后刷新，并同离线详情共享版本化封面', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    final manager = LocalManager();
    const id = 'shared-local-cover';
    final offlineType = ComicType.fromKey('offline-cover-regression');
    final otherType = fixture.type;
    LocalComic book(ComicType type, String file) => LocalComic(
      id: id,
      title: 'Offline book',
      subtitle: '',
      tags: const [],
      directory: App.cachePath,
      chapters: null,
      cover: file,
      comicType: type,
      downloadedChapters: const [],
      createdAt: DateTime(2026),
    );
    final first = book(offlineType, 'first.png');
    final second = book(offlineType, 'redownload.png');
    final other = book(otherType, 'other.png');
    History history(ComicType type) => History.fromMap({
      'id': id,
      'type': type.value,
      'time': DateTime(2026).millisecondsSinceEpoch,
      'cover': '',
    });
    final saved = history(offlineType);
    final otherHistory = history(otherType);
    await runWidgetIo(tester, () async {
      for (final (comic, width, height) in [
        (first, 20, 30),
        (second, 27, 11),
        (other, 24, 32),
      ]) {
        await comic.coverFile.writeAsBytes(
          img.encodePng(img.Image(width: width, height: height)),
        );
      }
      await manager.add(first);
      await manager.add(other);
      fixture.histories.addHistory(saved);
    });
    configureComicWidgets(
      tileImageProviderResolver: (comic) =>
          HistoryImageProvider.forTile(comic as History),
      coverChanges: manager.coverChanges,
    );
    addTearDown(() => configureComicWidgets());
    final mainTile = find.byKey(const Key('downloaded-history'));
    final otherTile = find.byKey(const Key('unrelated-history'));
    await tester.pumpWidget(
      fixture.withHome(
        Scaffold(
          body: Builder(
            builder: (context) => Row(
              children: [
                SimpleComicTile(
                  key: const Key('downloaded-history'),
                  comic: saved,
                  heroID: 90,
                  onTap: () =>
                      openComic(context, saved, read: false, heroID: 90),
                ),
                SimpleComicTile(
                  key: const Key('unrelated-history'),
                  comic: otherHistory,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Finder imageIn(Finder scope) =>
        find.descendant(of: scope, matching: find.byType(AnimatedImage));
    ImageProvider thumbnailIn(Finder scope) =>
        tester.widget<AnimatedImage>(imageIn(scope)).image;
    final firstThumbnail = thumbnailIn(mainTile);
    final otherKey = await thumbnailIn(
      otherTile,
    ).obtainKey(ImageConfiguration.empty);
    expect(await _decodedImageSize(tester, firstThumbnail), const Size(20, 30));
    final oldKey = await firstThumbnail.obtainKey(ImageConfiguration.empty);

    await runWidgetIo(tester, () async {
      final result = await manager.batchDeleteComics([first], false, false);
      expect(result.deleted, 1);
    });
    await tester.pump();
    expect(imageIn(mainTile), findsNothing);
    expect(fixture.histories.find(id, offlineType), isNotNull);
    expect(
      PaintingBinding.instance.imageCache.statusForKey(oldKey).tracked,
      isFalse,
    );
    expect(
      await thumbnailIn(otherTile).obtainKey(ImageConfiguration.empty),
      otherKey,
    );

    await runWidgetIo(tester, () => manager.add(second));
    await tester.pump();
    final newThumbnail = thumbnailIn(mainTile);
    final newKey = await newThumbnail.obtainKey(ImageConfiguration.empty);
    expect(newKey, isNot(oldKey));
    expect(await _decodedImageSize(tester, newThumbnail), const Size(27, 11));
    expect(
      await thumbnailIn(otherTile).obtainKey(ImageConfiguration.empty),
      otherKey,
    );

    await tester.tap(
      find.descendant(of: mainTile, matching: find.byType(AnimatedTapRegion)),
    );
    await _waitForText(tester, 'Read');
    await tester.pump(const Duration(milliseconds: 400));
    final detailImage = thumbnailIn(find.byType(ComicPage));
    expect(await detailImage.obtainKey(ImageConfiguration.empty), newKey);
    expect(await _decodedImageSize(tester, detailImage), const Size(27, 11));
  }, skip: !isSqliteAvailable());

  for (final failOld in [false, true]) {
    testWidgets('同路径换封面隔离迟到的旧加载和导出（oldFails=$failOld）', (tester) async {
      const cover = '${_remoteCoverDirectory}cover.png';
      final fixture = await _createFixture(
        tester,
        grouped: false,
        sourceKey: RemoteLibrarySource.sourceKey,
        loadComicDetails: RemoteLibrarySource.loadComicInfo,
      );
      final oldBytes = img.encodePng(img.Image(width: 12, height: 15));
      final newBytes = img.encodePng(img.Image(width: 960, height: 1440));
      final ops = _CoverActionOps()
        ..files[cover] = oldBytes
        ..files['${_remoteCoverDirectory}001.png'] = oldBytes;
      final localFile = File('${App.cachePath}/replacement.png')
        ..writeAsBytesSync(newBytes);
      final exported = File('${App.cachePath}/exported.png');
      const picker = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      final requestsStarted = Completer<void>();
      final release = Completer<void>();
      final changed = Completer<void>();
      var blockedRequests = 0;
      var holdOld = false;
      LocalFavoritesManager.cache = null;
      final favorites = LocalFavoritesManager();
      registerShowMessageHandler((_, message) {
        if (!changed.isCompleted && message == 'Cover updated') {
          changed.complete();
        }
      });
      final imageCache = PaintingBinding.instance.imageCache;
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        messenger.setMockMethodCallHandler(picker, null);
        registerShowMessageHandler(
          (context, message) => showToast(context: context, message: message),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await runWidgetIo(tester, () async {
          await ImageDownloader.debugFlushImageCacheWrites();
          await CacheManager.resetForTesting();
          await RemoteLibrarySource.resetCacheForTesting();
          await favorites.waitForPendingReads();
        });
        RemoteLibrarySource.resetOps();
        ImageDownloader.debugResetSourceImageLoading();
        imageCache.clear();
        imageCache.clearLiveImages();
        favorites.close();
      });
      await runWidgetIo(tester, () async {
        await CacheManager.resetForTesting();
        await RemoteLibrarySource.resetCacheForTesting();
        await favorites.init(reconcileReadingBinding: false);
      });
      CacheManager.debugDisableInitialScan = true;
      RemoteLibrarySource.ops = ops;
      appdata.settings['webdavComicLibrary'] = [
        'https://example.com/dav',
        'user',
        'pass',
      ];
      appdata.settings['webdavComicLibraryPath'] = '/manga/';
      messenger.setMockMethodCallHandler(
        picker,
        (call) async => switch (call.method) {
          'openFile' => [localFile.path],
          'getSavePath' => exported.path,
          _ => throw StateError('Unexpected picker request ${call.method}'),
        },
      );
      ImageDownloader.configureSourceImageLoading(
        thumbnailLoadingConfig: (_, path) => {
          'loadBytes': (CancelToken _) async {
            final bytes = ops.files[path]!;
            if (holdOld && path == cover) {
              if (++blockedRequests == 2) requestsStarted.complete();
              await release.future;
              if (failOld) throw StateError('old download failed');
            }
            return bytes;
          },
        },
      );
      await tester.pumpWidget(fixture.page);
      await _waitForText(tester, 'Read');
      final tappableCover = find.ancestor(
        of: _cachedCoverWithUrl(cover),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onLongPress != null &&
              widget.onTap != null,
        ),
      );
      await tester.tap(tappableCover);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      CachedImageProvider viewerProvider() =>
          tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
              as CachedImageProvider;
      final old = viewerProvider();
      expect(await _decodedImageSize(tester, old), const Size(12, 15));
      const oldWidth = 320;
      final exportSource = CachedImageProvider(
        cover,
        sourceKey: fixture.sourceKey,
      );
      await runWidgetIo(tester, () async {
        await CacheManager().delete(old.diskCacheKey);
        await CacheManager().delete(exportSource.diskCacheKey);
      });
      holdOld = true;
      final oldStream = CancellableResizeImage(
        old,
        width: oldWidth,
      ).resolve(ImageConfiguration.empty);
      final stale = Completer<Object>();
      final listener = ImageStreamListener(
        (info, _) {
          info.dispose();
          if (!stale.isCompleted) stale.complete('unexpected old frame');
        },
        onError: (error, _) {
          if (!stale.isCompleted) stale.complete(error);
        },
      );
      oldStream.addListener(listener);
      addTearDown(() => oldStream.removeListener(listener));
      final saving = saveComicCover(exportSource);
      await _pumpAsyncWork(tester, requestsStarted.future);
      holdOld = false;
      await tester.tap(find.byTooltip('Replace cover'));
      await _pumpAsyncWork(tester, changed.future);
      final current = viewerProvider();
      expect(current.url, old.url);
      expect(current.key, isNot(old.key));
      final updatedThumb = CancellableResizeImage(current, width: oldWidth);
      expect(
        await _decodedImageSize(tester, updatedThumb),
        const Size(320, 480),
      );
      final newCacheKey = await updatedThumb.obtainKey(
        ImageConfiguration.empty,
      );

      release.complete();
      expect(await _pumpAsyncWork(tester, stale.future), isA<StateError>());
      await _pumpAsyncWork(tester, saving);
      final export = img.decodePng(
        await tester.runAsync(exported.readAsBytes) ?? Uint8List(0),
      )!;
      expect((export.width, export.height), (960, 1440));
      await runWidgetIo(tester, () async {
        expect(await exported.readAsBytes(), newBytes);
        for (final key in [old.diskCacheKey, exportSource.diskCacheKey]) {
          final file = await CacheManager().findCache(key);
          expect(await file?.readAsBytes(), newBytes);
        }
      });
      expect(imageCache.statusForKey(newCacheKey).keepAlive, isTrue);

      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.tap(tappableCover);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        await _decodedImageSize(tester, viewerProvider()),
        const Size(960, 1440),
      );
    }, skip: !isSqliteAvailable());
  }

  testWidgets('云端封面查看器的替换与恢复同步详情、缓存和已有收藏历史', (tester) async {
    const defaultCover = '${_remoteCoverDirectory}001.png';
    const customCover = '${_remoteCoverDirectory}cover.png';
    const listCover = 'https://cover.test/stale-list.png';
    final defaultBytes = img.encodePng(img.Image(width: 4, height: 6));
    final customBytes = img.encodePng(img.Image(width: 6, height: 4));
    final fixture = await _createFixture(
      tester,
      grouped: false,
      sourceKey: RemoteLibrarySource.sourceKey,
      loadComicDetails: RemoteLibrarySource.loadComicInfo,
    );
    final ops = _CoverActionOps()..files[defaultCover] = defaultBytes;
    final localFile = File('${App.cachePath}/selected-cover.jpg')
      ..writeAsBytesSync(customBytes);
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    final networkCache = NetworkCacheManager();
    final cachedUri = Uri.https('cover.test', '/thumbnail');
    final imageCache = PaintingBinding.instance.imageCache;
    Completer<String>? pendingNotice;
    registerShowMessageHandler((_, message) {
      final notice = pendingNotice;
      if (notice != null && !notice.isCompleted) notice.complete(message);
    });
    LocalFavoritesManager.cache = null;
    final favorites = LocalFavoritesManager();
    addTearDown(() async {
      messenger.setMockMethodCallHandler(picker, null);
      registerShowMessageHandler((context, message) {
        showToast(context: context, message: message);
      });
      await tester.pumpWidget(const SizedBox.shrink());
      ImageDownloader.cancelAllLoadingImages();
      await runWidgetIo(tester, () async {
        await ImageDownloader.debugFlushImageCacheWrites();
        await CacheManager.resetForTesting();
        await RemoteLibrarySource.resetCacheForTesting();
        await favorites.waitForPendingReads();
      });
      RemoteLibrarySource.resetOps();
      ImageDownloader.debugResetSourceImageLoading();
      networkCache.clear();
      imageCache.clear();
      imageCache.clearLiveImages();
      favorites.close();
    });
    await runWidgetIo(tester, () async {
      await RemoteLibrarySource.resetCacheForTesting();
      await CacheManager.resetForTesting();
      await favorites.init(reconcileReadingBinding: false);
    });
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.ops = ops;
    appdata.settings['webdavComicLibrary'] = [
      'https://example.com/dav',
      'user',
      'pass',
    ];
    appdata.settings['webdavComicLibraryPath'] = '/manga/';
    messenger.setMockMethodCallHandler(picker, (call) async {
      expect(call.method, 'openFile');
      return [localFile.path];
    });
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, cover) async => {
        'loadBytes': (CancelToken token) async => ops.files[cover]!,
      },
    );

    List<String> diskKeys(String path) => [
      '$path@${fixture.sourceKey}@${fixture.comicId}',
      '$path@${fixture.sourceKey}',
    ];

    await runWidgetIo(tester, () async {
      for (final key in diskKeys(defaultCover)) {
        await CacheManager().writeCache(key, defaultBytes);
      }
      await CacheManager().writeCache(diskKeys(listCover).first, defaultBytes);
    });

    await tester.pumpWidget(
      fixture.withHome(
        ComicPage(
          id: fixture.comicId,
          sourceKey: fixture.sourceKey,
          cover: listCover,
        ),
      ),
    );
    await _waitForText(tester, 'Read');
    final folders = [
      favorites.createFolder('收藏甲'),
      favorites.createFolder('收藏乙'),
    ];
    final savedTime = DateTime.utc(2026, 1, 1);
    for (final folder in folders) {
      favorites.addComic(
        folder,
        FavoriteItem(
          id: fixture.comicId,
          name: '已收藏标题',
          coverPath: defaultCover,
          author: '已收藏作者',
          type: fixture.type,
          tags: ['标签:保留'],
          favoriteTime: savedTime,
        ),
      );
    }
    final history = fixture.makeHistory(ep: 1, page: 2)
      ..cover = defaultCover
      ..time = savedTime
      ..readDurationMs = 1234
      ..readEpisode.add('1');
    fixture.histories.addHistory(history);

    void expectSavedCover(String path) {
      for (final folder in folders) {
        final item = favorites.getComic(folder, fixture.comicId, fixture.type);
        expect(item.coverPath, path);
        expect(item.name, '已收藏标题');
        expect(item.author, '已收藏作者');
        expect(item.tags, ['标签:保留']);
      }
      final persisted = fixture.histories.getAll().single;
      expect(persisted.cover, path);
      expect(persisted.ep, 1);
      expect(persisted.page, 2);
      expect(persisted.readEpisode, {'1'});
      expect(
        persisted.time.millisecondsSinceEpoch,
        savedTime.millisecondsSinceEpoch,
      );
      expect(persisted.readDurationMs, 1234);
    }

    Future<List<Object>> seedMemoryCache(String path) async {
      final providers = <ImageProvider>[
        CachedImageProvider(
          path,
          sourceKey: fixture.sourceKey,
          cid: fixture.comicId,
        ),
        CachedImageProvider(path, sourceKey: fixture.sourceKey),
        HistoryImageProvider(history),
      ];
      final keys = <Object>[
        ...providers,
        for (final provider in providers)
          for (final width in [320, 480, 640])
            await ResizeImage(
              provider,
              width: width,
            ).obtainKey(ImageConfiguration.empty),
      ];
      for (final key in keys) {
        imageCache.putIfAbsent(
          key,
          () => OneFrameImageStreamCompleter(Completer<ImageInfo>().future),
        );
        expect(imageCache.containsKey(key), isTrue);
      }
      networkCache.setCache(
        NetworkCache(
          uri: cachedUri,
          requestHeaders: const {},
          responseHeaders: const {},
          data: path,
          time: DateTime.now(),
          size: path.length,
        ),
      );
      return keys;
    }

    Future<void> expectDiskCover(String path, Uint8List? bytes) =>
        runWidgetIo(tester, () async {
          for (final key in diskKeys(path)) {
            final file = await CacheManager().findCache(key);
            expect(await file?.readAsBytes(), bytes, reason: key);
          }
        });

    Future<Size> decodeCover(ImageProvider provider) async {
      final stream = provider.resolve(const ImageConfiguration());
      final decoded = Completer<Size>();
      final listener = ImageStreamListener(
        (info, _) {
          if (!decoded.isCompleted) {
            decoded.complete(
              Size(info.image.width.toDouble(), info.image.height.toDouble()),
            );
          }
          info.dispose();
        },
        onError: (error, stack) {
          if (!decoded.isCompleted) decoded.completeError(error, stack);
        },
      );
      stream.addListener(listener);
      try {
        return await _pumpAsyncWork(tester, decoded.future);
      } finally {
        stream.removeListener(listener);
      }
    }

    Future<Size> viewerCoverSize(String cover) {
      expect(find.byType(ComicCoverViewer), findsOneWidget);
      final viewer = tester.widget<PhotoView>(find.byType(PhotoView));
      final provider = viewer.imageProvider as CachedImageProvider;
      expect(provider.url, cover);
      return decodeCover(provider);
    }

    Future<void> openViewer(String cover) async {
      final tapTarget = find.ancestor(
        of: _cachedCoverWithUrl(cover),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onTap != null &&
              widget.onLongPress != null,
        ),
      );
      await tester.tap(tapTarget);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await viewerCoverSize(cover);
    }

    final originalCover = tester.widget<AnimatedImage>(
      _cachedCoverWithUrl(defaultCover),
    );
    expect(await decodeCover(originalCover.image), const Size(4, 6));
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    expect(find.text('Replace cover'), findsOneWidget);
    expect(find.text('Restore default cover'), findsNothing);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();

    await openViewer(defaultCover);
    expect(find.byTooltip('Replace cover'), findsOneWidget);
    expect(find.byTooltip('Restore default cover'), findsNothing);
    final beforeReplace = await seedMemoryCache(defaultCover);
    final replaceNotice = pendingNotice = Completer<String>();
    await tester.tap(find.byTooltip('Replace cover'));
    expect(await _pumpAsyncWork(tester, replaceNotice.future), 'Cover updated');
    await tester.pump(const Duration(milliseconds: 400));

    expect(ops.files[customCover], customBytes);
    expect(find.byTooltip('Restore default cover'), findsOneWidget);
    expect(await viewerCoverSize(customCover), const Size(6, 4));
    expectSavedCover(customCover);
    await expectDiskCover(defaultCover, null);
    await expectDiskCover(customCover, customBytes);
    for (final key in beforeReplace) {
      expect(imageCache.containsKey(key), isFalse);
    }
    expect(networkCache.getCache(cachedUri), isNull);

    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(_cachedCoverWithUrl(customCover), findsOneWidget);
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    expect(find.text('Replace cover'), findsOneWidget);
    expect(find.text('Restore default cover'), findsOneWidget);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();

    await openViewer(customCover);
    final beforeRestore = await seedMemoryCache(customCover);
    final restoreNotice = pendingNotice = Completer<String>();
    await tester.tap(find.byTooltip('Restore default cover'));
    await tester.pumpAndSettle();
    expect(ops.files[customCover], customBytes);
    await tester.tap(find.text('Confirm'));
    expect(
      await _pumpAsyncWork(tester, restoreNotice.future),
      'Default cover restored',
    );
    await tester.pump(const Duration(milliseconds: 400));

    expect(ops.files.keys, [defaultCover]);
    expect(find.byTooltip('Replace cover'), findsOneWidget);
    expect(find.byTooltip('Restore default cover'), findsNothing);
    expect(await viewerCoverSize(defaultCover), const Size(4, 6));
    expectSavedCover(defaultCover);
    await expectDiskCover(customCover, null);
    for (final key in beforeRestore) {
      expect(imageCache.containsKey(key), isFalse);
    }
    expect(networkCache.getCache(cachedUri), isNull);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(_cachedCoverWithUrl(defaultCover), findsOneWidget);
  }, skip: !isSqliteAvailable());

  testWidgets('本地封面查看器在后台元数据更新后同步刷新并可正常保存', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    final manager = LocalManager();
    final comicDir = Directory('${App.cachePath}/local-viewer-update')
      ..createSync(recursive: true);
    final coverImage = img.Image(width: 22, height: 34);
    img.fill(coverImage, color: img.ColorRgb8(210, 40, 60));
    final coverBytes = img.encodePng(coverImage);
    File('${comicDir.path}/cover.png').writeAsBytesSync(coverBytes);

    final createdAt = DateTime(2026, 2, 1);
    final local = LocalComic(
      id: 'local-viewer-meta',
      title: 'Local Viewer Comic',
      subtitle: 'Original Author',
      tags: const ['TagA'],
      directory: comicDir.path,
      chapters: null,
      cover: 'cover.png',
      comicType: ComicType.local,
      downloadedChapters: const [],
      createdAt: createdAt,
    );
    await runWidgetIo(tester, () => manager.add(local));

    final exported = File('${App.cachePath}/local-viewer-exported.png');
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    final notices = <String>[];
    registerShowMessageHandler((_, message) => notices.add(message));
    messenger.setMockMethodCallHandler(picker, (call) async {
      expect(call.method, 'getSavePath');
      return exported.path;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(picker, null);
      registerShowMessageHandler(
        (context, message) => showToast(context: context, message: message),
      );
    });

    await tester.pumpWidget(
      fixture.withHome(
        ComicPage(id: local.id, sourceKey: local.sourceKey, title: local.title),
      ),
    );
    await _waitForText(tester, 'Read');

    final coverFinder = find.byWidgetPredicate(
      (widget) =>
          widget is AnimatedImage &&
          widget.image is ResizeImage &&
          (widget.image as ResizeImage).imageProvider
              is LocalComicImageProvider,
    );
    await tester.tap(
      find.ancestor(
        of: coverFinder,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onTap != null &&
              widget.onLongPress != null,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ComicCoverViewer), findsOneWidget);

    LocalComicImageProvider viewerProvider() =>
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
            as LocalComicImageProvider;
    final before = viewerProvider();
    expect(await _decodedImageSize(tester, before), const Size(22, 34));

    // 后台仅更新元数据，触发本地封面索引版本递增并驱逐旧原图缓存。
    await runWidgetIo(
      tester,
      () => manager.updateImportedDetails(
        LocalComic(
          id: local.id,
          title: local.title,
          subtitle: 'Updated Author',
          tags: const ['TagA', 'ScrapedTag'],
          directory: comicDir.path,
          chapters: null,
          cover: 'cover.png',
          comicType: ComicType.local,
          downloadedChapters: const [],
          createdAt: createdAt,
          description: 'Scraped description',
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    final after = viewerProvider();
    expect(after.version, greaterThan(before.version));
    expect(after, same(manager.findIndexedCover(local.id, local.comicType)));

    await tester.tap(find.byTooltip('Save Image'));
    for (var i = 0; i < 100 && !exported.existsSync(); i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await tester.pump(const Duration(milliseconds: 150));
    expect(notices, isEmpty);
    expect(exported.existsSync(), isTrue);
    final savedBytes = await tester.runAsync(exported.readAsBytes);
    final decoded = img.decodePng(savedBytes!)!;
    expect((decoded.width, decoded.height), (22, 34));
    final pixel = decoded.getPixel(0, 0);
    expect((pixel.r, pixel.g, pixel.b), (210, 40, 60));
  }, skip: !isSqliteAvailable());

  for (final insertReplacement in [false, true]) {
    testWidgets(
      '本地封面查看器在作品删除后拒绝保存并提示失败（reinsert=$insertReplacement）',
      (tester) async {
        final fixture = await _createFixture(tester, grouped: false);
        final manager = LocalManager();
        final dirA = Directory('${App.cachePath}/local-del-a')
          ..createSync(recursive: true);
        final dirB = Directory('${App.cachePath}/local-del-b')
          ..createSync(recursive: true);
        final imageA = img.Image(width: 18, height: 24);
        img.fill(imageA, color: img.ColorRgb8(200, 30, 30));
        File('${dirA.path}/cover.png').writeAsBytesSync(img.encodePng(imageA));
        final imageB = img.Image(width: 30, height: 14);
        img.fill(imageB, color: img.ColorRgb8(30, 180, 50));
        File('${dirB.path}/cover.png').writeAsBytesSync(img.encodePng(imageB));

        final comicA = LocalComic(
          id: 'local-del-target',
          title: 'Deleted Comic',
          subtitle: '',
          tags: const [],
          directory: dirA.path,
          chapters: null,
          cover: 'cover.png',
          comicType: ComicType.local,
          downloadedChapters: const [],
          createdAt: DateTime(2026, 3, 1),
        );
        await runWidgetIo(tester, () => manager.add(comicA));
        final initialProvider = manager.findIndexedCover(
          comicA.id,
          comicA.comicType,
        )!;

        final exported = File('${App.cachePath}/should-not-export.png');
        var savePickerCalls = 0;
        const picker = MethodChannel('plugins.flutter.io/file_selector');
        final messenger = tester.binding.defaultBinaryMessenger;
        final notice = Completer<String>();
        registerShowMessageHandler((_, message) {
          if (!notice.isCompleted) notice.complete(message);
        });
        messenger.setMockMethodCallHandler(picker, (call) async {
          savePickerCalls++;
          return exported.path;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(picker, null);
          registerShowMessageHandler(
            (context, message) => showToast(context: context, message: message),
          );
        });

        await tester.pumpWidget(
          fixture.withHome(
            ComicCoverViewer(
              imageProvider: initialProvider,
              title: comicA.title,
              heroTag: 'deleted-local-cover',
            ),
          ),
        );
        await tester.pump();
        expect(
          await _decodedImageSize(tester, initialProvider),
          const Size(18, 24),
        );

        await runWidgetIo(tester, () async {
          manager.remove(comicA.id, comicA.comicType);
          if (insertReplacement) {
            await manager.add(
              LocalComic(
                id: comicA.id,
                title: 'Replacement Comic',
                subtitle: '',
                tags: const [],
                directory: dirB.path,
                chapters: null,
                cover: 'cover.png',
                comicType: ComicType.local,
                downloadedChapters: const [],
                createdAt: DateTime(2026, 3, 2),
              ),
            );
          }
        });
        await tester.pump();

        await tester.tap(find.byTooltip('Save Image'));
        expect(await _pumpAsyncWork(tester, notice.future), 'Error');
        expect(savePickerCalls, 0);
        expect(exported.existsSync(), isFalse);
        expect(tester.takeException(), isNull);
      },
      skip: !isSqliteAvailable(),
    );
  }

  testWidgets('带远端 URL 的收藏卡片走本地兜底后删除重下不命中旧分桶且跨类型隔离', (tester) async {
    final fixture = await _createFixture(tester, grouped: false);
    final manager = LocalManager();
    final imageCache = PaintingBinding.instance.imageCache;
    const id = 'fav-fallback-shared';
    const remoteUrl = 'https://example.invalid/favorite-cover.png';
    final typeA = ComicType.fromKey('fav_source_a');
    final typeB = ComicType.fromKey('fav_source_b');

    Future<Uint8List> solidPng(
      int width,
      int height,
      int r,
      int g,
      int b,
    ) async {
      final image = img.Image(width: width, height: height);
      img.fill(image, color: img.ColorRgb8(r, g, b));
      return img.encodePng(image);
    }

    LocalComic makeLocal(ComicType type, String file) => LocalComic(
      id: id,
      title: 'Local $type',
      subtitle: '',
      tags: const [],
      directory: App.cachePath,
      chapters: null,
      cover: file,
      comicType: type,
      downloadedChapters: const [],
      createdAt: DateTime(2026, 4, 1),
    );

    final localA1 = makeLocal(typeA, 'fav_a1.png');
    final localA2 = makeLocal(typeA, 'fav_a2.png');
    final localB = makeLocal(typeB, 'fav_b.png');
    final favA = FavoriteItem(
      id: id,
      name: 'Favorite A',
      coverPath: remoteUrl,
      author: 'Author A',
      type: typeA,
      tags: const [],
    );
    final favB = FavoriteItem(
      id: id,
      name: 'Favorite B',
      coverPath: remoteUrl,
      author: 'Author B',
      type: typeB,
      tags: const [],
    );
    final favWithoutLocal = FavoriteItem(
      id: 'remote-only-fav',
      name: 'Remote Only',
      coverPath: remoteUrl,
      author: 'Author R',
      type: typeA,
      tags: const [],
    );

    await runWidgetIo(tester, () async {
      await CacheManager.resetForTesting();
      await localA1.coverFile.writeAsBytes(await solidPng(20, 30, 220, 20, 20));
      await localA2.coverFile.writeAsBytes(await solidPng(36, 18, 20, 200, 40));
      await localB.coverFile.writeAsBytes(await solidPng(24, 32, 20, 40, 220));
      await manager.add(localA1);
      await manager.add(localB);
    });
    CacheManager.debugDisableInitialScan = true;
    // 模拟离线：远端下载失败，且磁盘无远端缓存，强制走本地兜底图。
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, _) => {
        'loadBytes': (CancelToken _) async =>
            throw StateError('offline: remote unavailable'),
      },
    );
    configureComicWidgets(
      tileImageProviderResolver: debugResolveComicTileImageProvider,
      coverChanges: manager.coverChanges,
    );
    addTearDown(() async {
      configureComicWidgets();
      ImageDownloader.debugResetSourceImageLoading();
      await runWidgetIo(tester, () => CacheManager.resetForTesting());
      imageCache.clear();
      imageCache.clearLiveImages();
    });

    // 无本地作品时，远端收藏卡片保持与普通远端图片相同的缓存键（不退化复用）。
    final remoteOnlyProvider =
        debugResolveComicTileImageProvider(favWithoutLocal)
            as CachedImageProvider;
    final plainRemoteProvider = CachedImageProvider(
      remoteUrl,
      sourceKey: favWithoutLocal.sourceKey,
      cid: favWithoutLocal.id,
    );
    expect(remoteOnlyProvider, plainRemoteProvider);

    Widget buildFavoritesPage() => fixture.withHome(
      Scaffold(
        body: Row(
          children: [
            SimpleComicTile(key: const Key('fav-tile-a'), comic: favA),
            SimpleComicTile(key: const Key('fav-tile-b'), comic: favB),
          ],
        ),
      ),
    );

    await tester.pumpWidget(buildFavoritesPage());

    Finder imageIn(Finder scope) =>
        find.descendant(of: scope, matching: find.byType(AnimatedImage));
    ImageProvider providerIn(Finder scope) =>
        tester.widget<AnimatedImage>(imageIn(scope)).image;
    final tileA = find.byKey(const Key('fav-tile-a'));
    final tileB = find.byKey(const Key('fav-tile-b'));

    final firstProviderA = providerIn(tileA);
    final firstProviderB = providerIn(tileB);
    final firstKeyA = await firstProviderA.obtainKey(ImageConfiguration.empty);
    final firstKeyB = await firstProviderB.obtainKey(ImageConfiguration.empty);
    expect(firstKeyA, isNot(firstKeyB));
    expect(await _decodedImageSize(tester, firstProviderA), const Size(20, 30));
    expect(await _decodedImageSize(tester, firstProviderB), const Size(24, 32));
    await tester.pump(const Duration(milliseconds: 250));

    // 保留收藏，删除 A 的本地下载并以相同 (id, typeA) 重新下载不同尺寸/颜色封面。
    await runWidgetIo(tester, () async {
      final deleted = await manager.batchDeleteComics([localA1], false, false);
      expect(deleted.deleted, 1);
    });
    await tester.pump();
    expect(imageCache.statusForKey(firstKeyA).tracked, isFalse);
    expect(
      await providerIn(tileB).obtainKey(ImageConfiguration.empty),
      firstKeyB,
    );

    await runWidgetIo(tester, () => manager.add(localA2));
    await tester.pump();
    final updatedProviderA = providerIn(tileA);
    final updatedKeyA = await updatedProviderA.obtainKey(
      ImageConfiguration.empty,
    );
    expect(updatedKeyA, isNot(firstKeyA));
    expect(
      await _decodedImageSize(tester, updatedProviderA),
      const Size(36, 18),
    );
    await tester.pump(const Duration(milliseconds: 250));
    final rawA = tester.widget<RawImage>(
      find.descendant(of: tileA, matching: find.byType(RawImage)),
    );
    expect((rawA.image!.width, rawA.image!.height), (36, 18));

    // 修改/删除类型 B 不污染类型 A。
    await runWidgetIo(tester, () async {
      manager.remove(localB.id, localB.comicType);
    });
    await tester.pump();
    expect(
      await providerIn(tileA).obtainKey(ImageConfiguration.empty),
      updatedKeyA,
    );
    expect(
      await _decodedImageSize(tester, providerIn(tileA)),
      const Size(36, 18),
    );

    // 离开并重进收藏页：重建后依然展示新封面，不命中旧分桶。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pumpWidget(buildFavoritesPage());
    final reopenedProviderA = providerIn(tileA);
    final reopenedKeyA = await reopenedProviderA.obtainKey(
      ImageConfiguration.empty,
    );
    expect(reopenedKeyA, updatedKeyA);
    expect(reopenedKeyA, isNot(firstKeyA));
    expect(
      await _decodedImageSize(tester, reopenedProviderA),
      const Size(36, 18),
    );
  }, skip: !isSqliteAvailable());

  testWidgets('云端换图上传被 403 拒绝时保留原有离线缓存与版本，且并发不回滚新版本', (tester) async {
    const cover = '${_remoteCoverDirectory}cover.png';
    final oldBytes = img.encodePng(img.Image(width: 10, height: 14));
    final newBytes = img.encodePng(img.Image(width: 20, height: 28));
    final fixture = await _createFixture(
      tester,
      grouped: false,
      sourceKey: RemoteLibrarySource.sourceKey,
      loadComicDetails: RemoteLibrarySource.loadComicInfo,
    );
    final ops = _CoverActionOps()
      ..files[cover] = oldBytes
      ..files['${_remoteCoverDirectory}001.png'] = oldBytes
      ..onUpload = (_, remotePath) async {
        throw RemoteLibraryAuthenticationException(remotePath, statusCode: 403);
      };
    final localFile = File('${App.cachePath}/rejected-cover.png')
      ..writeAsBytesSync(newBytes);
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    final imageCache = PaintingBinding.instance.imageCache;
    Completer<String>? pendingNotice;
    registerShowMessageHandler((_, message) {
      final notice = pendingNotice;
      if (notice != null && !notice.isCompleted) notice.complete(message);
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(picker, null);
      registerShowMessageHandler(
        (context, message) => showToast(context: context, message: message),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      ImageDownloader.cancelAllLoadingImages();
      await runWidgetIo(tester, () async {
        await ImageDownloader.debugFlushImageCacheWrites();
        await CacheManager.resetForTesting();
        await RemoteLibrarySource.resetCacheForTesting();
      });
      RemoteLibrarySource.resetOps();
      ImageDownloader.debugResetSourceImageLoading();
      imageCache.clear();
      imageCache.clearLiveImages();
    });
    await runWidgetIo(tester, () async {
      await RemoteLibrarySource.resetCacheForTesting();
      await CacheManager.resetForTesting();
    });
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.ops = ops;
    appdata.settings['webdavComicLibrary'] = [
      'https://example.com/dav',
      'user',
      'pass',
    ];
    appdata.settings['webdavComicLibraryPath'] = '/manga/';
    messenger.setMockMethodCallHandler(
      picker,
      (call) async => [localFile.path],
    );
    var networkDisabled = false;
    final original = _PendingCoverLoad();
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, path) => {
        'loadBytes': (CancelToken _) async {
          if (networkDisabled) throw StateError('offline');
          if (path == cover) await original.waitForUpdate();
          return ops.files[path]!;
        },
      },
    );

    final diskKeyWithCid = ThumbnailCacheVersion.diskKey(
      cover,
      fixture.sourceKey,
      fixture.comicId,
    );
    final diskKeyWithoutCid = ThumbnailCacheVersion.diskKey(
      cover,
      fixture.sourceKey,
      null,
    );
    await runWidgetIo(tester, () async {
      await CacheManager().writeCache(diskKeyWithCid, oldBytes);
      await CacheManager().writeCache(diskKeyWithoutCid, oldBytes);
    });

    await tester.pumpWidget(fixture.page);
    await _waitForText(tester, 'Read');
    await original.prepare(tester, cover, diskKeyWithCid);
    await tester.tap(
      find.ancestor(
        of: _cachedCoverWithUrl(cover),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onTap != null &&
              widget.onLongPress != null,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final beforeProvider =
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
            as CachedImageProvider;
    final versionBefore = ThumbnailCacheVersion.of(cover, fixture.sourceKey);

    final errorNotice = pendingNotice = Completer<String>();
    await original.replace(tester, ops, beforeProvider, oldBytes);
    expect(
      await _pumpAsyncWork(tester, errorNotice.future),
      contains('Could not replace cover'),
    );
    await tester.pump(const Duration(milliseconds: 400));

    // 403 拒绝未改动远端：两种磁盘缓存键完整保留，版本恢复且离线仍可读原图。
    expect(
      ThumbnailCacheVersion.of(cover, fixture.sourceKey),
      same(versionBefore),
    );
    networkDisabled = true;
    await runWidgetIo(tester, () async {
      for (final key in [diskKeyWithCid, diskKeyWithoutCid]) {
        final file = await CacheManager().findCache(key);
        expect(await file?.readAsBytes(), oldBytes, reason: key);
      }
      expect(await beforeProvider.loadOriginalBytes(), oldBytes);
    });
    expect(await _decodedImageSize(tester, beforeProvider), const Size(10, 14));
    await _waitForRenderedRawImage(
      tester,
      find.descendant(
        of: find.byType(PhotoView),
        matching: find.byType(RawImage),
      ),
      expectedWidth: 10,
      expectedHeight: 14,
    );
    expect(
      find.descendant(
        of: find.byType(PhotoView),
        matching: find.byType(AnimatedImage),
      ),
      findsNothing,
    );

    // 验证并发抢占保护：若已有更新的 ThumbnailCacheUpdate 接管，旧 rollback 不得覆盖新版本。
    const concurrentPath = '/manga/concurrent/cover.png';
    final initialVer = ThumbnailCacheVersion.of(
      concurrentPath,
      fixture.sourceKey,
    );
    final update1 = ThumbnailCacheUpdate(fixture.sourceKey)
      ..include([concurrentPath]);
    final update2 = ThumbnailCacheUpdate(fixture.sourceKey)
      ..include([concurrentPath]);
    final ver2 = ThumbnailCacheVersion.of(concurrentPath, fixture.sourceKey);
    expect(ver2, isNot(same(initialVer)));
    update1.rollback();
    expect(
      ThumbnailCacheVersion.of(concurrentPath, fixture.sourceKey),
      same(ver2),
    );
    update2.finish();
  }, skip: !isSqliteAvailable());

  testWidgets('云端换图上传成功后刷新失败时查看器与详情页同步展示并保存新图（同扩展名）', (tester) async {
    const cover = '${_remoteCoverDirectory}cover.png';
    final oldImage = img.Image(width: 10, height: 14);
    img.fill(oldImage, color: img.ColorRgb8(210, 40, 40));
    final oldBytes = img.encodePng(oldImage);
    final newImage = img.Image(width: 24, height: 30);
    img.fill(newImage, color: img.ColorRgb8(30, 180, 70));
    final newBytes = img.encodePng(newImage);
    final fixture = await _createFixture(
      tester,
      grouped: false,
      sourceKey: RemoteLibrarySource.sourceKey,
      loadComicDetails: RemoteLibrarySource.loadComicInfo,
    );
    var failRefreshReadDir = false;
    final ops = _CoverActionOps()
      ..files[cover] = oldBytes
      ..files['${_remoteCoverDirectory}001.png'] = oldBytes;
    ops.onUpload = (localPath, remotePath) async {
      ops.files[remotePath] = await File(localPath).readAsBytes();
      failRefreshReadDir = true;
    };
    ops.onReadDir = (remotePath, refresh) async {
      if (failRefreshReadDir && remotePath == _remoteCoverDirectory) {
        throw StateError('directory refresh failed after upload');
      }
      if (remotePath == '/manga/') {
        return const [
          RemoteLibraryEntry(
            name: 'flat-comic',
            isDirectory: true,
            eTag: 'directory',
          ),
        ];
      }
      return [
        for (final entry in ops.files.entries)
          RemoteLibraryEntry(
            name: entry.key.substring(remotePath.length),
            isDirectory: false,
            size: entry.value.length,
            eTag: 'file-${entry.value.length}',
          ),
      ];
    };

    final localFile = File('${App.cachePath}/refresh-fail-cover.png')
      ..writeAsBytesSync(newBytes);
    final exported = File('${App.cachePath}/refresh-fail-exported.png');
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    final imageCache = PaintingBinding.instance.imageCache;
    Completer<String>? pendingNotice;
    registerShowMessageHandler((_, message) {
      final notice = pendingNotice;
      if (notice != null && !notice.isCompleted) notice.complete(message);
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(picker, null);
      registerShowMessageHandler(
        (context, message) => showToast(context: context, message: message),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      ImageDownloader.cancelAllLoadingImages();
      await runWidgetIo(tester, () async {
        await ImageDownloader.debugFlushImageCacheWrites();
        await CacheManager.resetForTesting();
        await RemoteLibrarySource.resetCacheForTesting();
      });
      RemoteLibrarySource.resetOps();
      ImageDownloader.debugResetSourceImageLoading();
      imageCache.clear();
      imageCache.clearLiveImages();
    });
    await runWidgetIo(tester, () async {
      await RemoteLibrarySource.resetCacheForTesting();
      await CacheManager.resetForTesting();
    });
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.ops = ops;
    appdata.settings['webdavComicLibrary'] = [
      'https://example.com/dav',
      'user',
      'pass',
    ];
    appdata.settings['webdavComicLibraryPath'] = '/manga/';
    messenger.setMockMethodCallHandler(picker, (call) async {
      if (call.method == 'getSavePath') return exported.path;
      return [localFile.path];
    });
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, path) => {
        'loadBytes': (CancelToken _) async => ops.files[path]!,
      },
    );

    final diskKeyWithCid = ThumbnailCacheVersion.diskKey(
      cover,
      fixture.sourceKey,
      fixture.comicId,
    );
    final diskKeyWithoutCid = ThumbnailCacheVersion.diskKey(
      cover,
      fixture.sourceKey,
      null,
    );
    await runWidgetIo(tester, () async {
      await CacheManager().writeCache(diskKeyWithCid, oldBytes);
      await CacheManager().writeCache(diskKeyWithoutCid, oldBytes);
    });

    await tester.pumpWidget(fixture.page);
    await _waitForText(tester, 'Read');
    await tester.tap(
      find.ancestor(
        of: _cachedCoverWithUrl(cover),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onTap != null &&
              widget.onLongPress != null,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final oldProvider =
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
            as CachedImageProvider;
    final versionBefore = ThumbnailCacheVersion.of(cover, fixture.sourceKey);
    expect(await _decodedImageSize(tester, oldProvider), const Size(10, 14));

    final errorNotice = pendingNotice = Completer<String>();
    await tester.tap(find.byTooltip('Replace cover'));
    expect(
      await _pumpAsyncWork(tester, errorNotice.future),
      contains('远端封面已变更'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 留在已打开的 ComicCoverViewer 中直接核对 PhotoView、渲染帧与保存导出均为新图。
    expect(
      ThumbnailCacheVersion.of(cover, fixture.sourceKey),
      isNot(same(versionBefore)),
    );
    expect(imageCache.containsKey(oldProvider), isFalse);
    final viewerProvider =
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
            as CachedImageProvider;
    expect(viewerProvider.url, cover);
    expect(viewerProvider.key, isNot(oldProvider.key));

    final viewerRawImage = await _waitForRenderedRawImage(
      tester,
      find.descendant(
        of: find.byType(PhotoView),
        matching: find.byType(RawImage),
      ),
      expectedWidth: 24,
      expectedHeight: 30,
    );
    expect(await _firstPixelRgb(tester, viewerRawImage), (30, 180, 70));

    await tester.tap(find.byTooltip('Save Image'));
    await _waitForFile(tester, exported);
    final savedBytes = await tester.runAsync(exported.readAsBytes);
    final savedImage = img.decodePng(savedBytes!)!;
    expect((savedImage.width, savedImage.height), (24, 30));
    final savedPixel = savedImage.getPixel(0, 0);
    expect((savedPixel.r, savedPixel.g, savedPixel.b), (30, 180, 70));

    // 返回真实 ComicPage 详情页，确认真实封面组件也已展示新图。
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    final detailCover = _cachedCoverWithUrl(cover);
    expect(detailCover, findsOneWidget);
    final detailRawImage = await _waitForRenderedRawImage(
      tester,
      find.descendant(of: detailCover, matching: find.byType(RawImage)),
      expectedWidth: 24,
      expectedHeight: 30,
    );
    expect(await _firstPixelRgb(tester, detailRawImage), (30, 180, 70));
  }, skip: !isSqliteAvailable());

  testWidgets('云端换图跨扩展名上传成功且删旧图后刷新失败时查看器与详情页切换新路径不请求 404', (tester) async {
    const oldCover = '${_remoteCoverDirectory}cover.jpg';
    const newCover = '${_remoteCoverDirectory}cover.png';
    final oldImage = img.Image(width: 10, height: 14);
    img.fill(oldImage, color: img.ColorRgb8(210, 40, 40));
    final oldBytes = img.encodeJpg(oldImage, quality: 100);
    final newImage = img.Image(width: 24, height: 30);
    img.fill(newImage, color: img.ColorRgb8(40, 90, 220));
    final newBytes = img.encodePng(newImage);
    final fixture = await _createFixture(
      tester,
      grouped: false,
      sourceKey: RemoteLibrarySource.sourceKey,
      loadComicDetails: RemoteLibrarySource.loadComicInfo,
    );
    var failRefreshReadDir = false;
    var uploadStarted = false;
    final requestedAfterUpload = <String>[];
    final ops = _CoverActionOps()
      ..files[oldCover] = oldBytes
      ..files['${_remoteCoverDirectory}001.png'] = oldBytes;
    ops.onUpload = (localPath, remotePath) async {
      uploadStarted = true;
      ops.files[remotePath] = await File(localPath).readAsBytes();
      failRefreshReadDir = true;
    };
    ops.onReadDir = (remotePath, refresh) async {
      if (failRefreshReadDir && remotePath == _remoteCoverDirectory) {
        throw StateError('directory refresh failed after cross-ext upload');
      }
      if (remotePath == '/manga/') {
        return const [
          RemoteLibraryEntry(
            name: 'flat-comic',
            isDirectory: true,
            eTag: 'directory',
          ),
        ];
      }
      return [
        for (final entry in ops.files.entries)
          RemoteLibraryEntry(
            name: entry.key.substring(remotePath.length),
            isDirectory: false,
            size: entry.value.length,
            eTag: 'file-${entry.value.length}',
          ),
      ];
    };

    final localFile = File('${App.cachePath}/cross-ext-new-cover.png')
      ..writeAsBytesSync(newBytes);
    final exported = File('${App.cachePath}/cross-ext-exported.png');
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    final messenger = tester.binding.defaultBinaryMessenger;
    final imageCache = PaintingBinding.instance.imageCache;
    Completer<String>? pendingNotice;
    registerShowMessageHandler((_, message) {
      final notice = pendingNotice;
      if (notice != null && !notice.isCompleted) notice.complete(message);
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(picker, null);
      registerShowMessageHandler(
        (context, message) => showToast(context: context, message: message),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      ImageDownloader.cancelAllLoadingImages();
      await runWidgetIo(tester, () async {
        await ImageDownloader.debugFlushImageCacheWrites();
        await CacheManager.resetForTesting();
        await RemoteLibrarySource.resetCacheForTesting();
      });
      RemoteLibrarySource.resetOps();
      ImageDownloader.debugResetSourceImageLoading();
      imageCache.clear();
      imageCache.clearLiveImages();
    });
    await runWidgetIo(tester, () async {
      await RemoteLibrarySource.resetCacheForTesting();
      await CacheManager.resetForTesting();
    });
    CacheManager.debugDisableInitialScan = true;
    RemoteLibrarySource.ops = ops;
    appdata.settings['webdavComicLibrary'] = [
      'https://example.com/dav',
      'user',
      'pass',
    ];
    appdata.settings['webdavComicLibraryPath'] = '/manga/';
    messenger.setMockMethodCallHandler(picker, (call) async {
      if (call.method == 'getSavePath') return exported.path;
      return [localFile.path];
    });
    ImageDownloader.configureSourceImageLoading(
      thumbnailLoadingConfig: (_, path) => {
        'loadBytes': (CancelToken _) async {
          if (uploadStarted) requestedAfterUpload.add(path);
          final data = ops.files[path];
          if (data == null) throw StateError('HTTP 404: $path');
          return data;
        },
      },
    );

    await tester.pumpWidget(fixture.page);
    await _waitForText(tester, 'Read');
    await tester.tap(
      find.ancestor(
        of: _cachedCoverWithUrl(oldCover),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onTap != null &&
              widget.onLongPress != null,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _waitForRenderedRawImage(
      tester,
      find.descendant(
        of: find.byType(PhotoView),
        matching: find.byType(RawImage),
      ),
      expectedWidth: 10,
      expectedHeight: 14,
    );

    final errorNotice = pendingNotice = Completer<String>();
    await tester.tap(find.byTooltip('Replace cover'));
    expect(
      await _pumpAsyncWork(tester, errorNotice.future),
      contains('远端封面已变更'),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    // 旧 .jpg 文件已在远端删除；查看器必须切换到新 .png 路径并展示/导出新图。
    expect(ops.files.containsKey(oldCover), isFalse);
    expect(ops.files.containsKey(newCover), isTrue);
    final viewerProvider =
        tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
            as CachedImageProvider;
    expect(viewerProvider.url, newCover);
    final viewerRawImage = await _waitForRenderedRawImage(
      tester,
      find.descendant(
        of: find.byType(PhotoView),
        matching: find.byType(RawImage),
      ),
      expectedWidth: 24,
      expectedHeight: 30,
    );
    expect(await _firstPixelRgb(tester, viewerRawImage), (40, 90, 220));

    await tester.tap(find.byTooltip('Save Image'));
    await _waitForFile(tester, exported);
    final savedBytes = await tester.runAsync(exported.readAsBytes);
    final savedImage = img.decodePng(savedBytes!)!;
    expect((savedImage.width, savedImage.height), (24, 30));
    final savedPixel = savedImage.getPixel(0, 0);
    expect((savedPixel.r, savedPixel.g, savedPixel.b), (40, 90, 220));

    // 返回真实 ComicPage 详情页，必须切到新路径加载新图且不请求已删旧路径 404。
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(_cachedCoverWithUrl(oldCover), findsNothing);
    final detailCover = _cachedCoverWithUrl(newCover);
    expect(detailCover, findsOneWidget);
    final detailRawImage = await _waitForRenderedRawImage(
      tester,
      find.descendant(of: detailCover, matching: find.byType(RawImage)),
      expectedWidth: 24,
      expectedHeight: 30,
    );
    expect(await _firstPixelRgb(tester, detailRawImage), (40, 90, 220));
    expect(requestedAfterUpload, isNot(contains(oldCover)));
  }, skip: !isSqliteAvailable());

  for (final scenario in [
    (
      label: '503带too many requests文本',
      error: const RemoteStorageException(
        'HTTP 503: too many requests',
        code: '503',
      ),
    ),
    (label: '上传超时', error: TimeoutException('upload timed out')),
  ]) {
    testWidgets(
      '云端换图结果不确定（${scenario.label}）时不回滚旧缓存且查看器不保留可保存旧图',
      (tester) async {
        const cover = '${_remoteCoverDirectory}cover.png';
        final oldImage = img.Image(width: 10, height: 14);
        img.fill(oldImage, color: img.ColorRgb8(210, 40, 40));
        final oldBytes = img.encodePng(oldImage);
        final newImage = img.Image(width: 24, height: 30);
        img.fill(newImage, color: img.ColorRgb8(50, 170, 210));
        final newBytes = img.encodePng(newImage);
        final fixture = await _createFixture(
          tester,
          grouped: false,
          sourceKey: RemoteLibrarySource.sourceKey,
          loadComicDetails: RemoteLibrarySource.loadComicInfo,
        );
        final ops = _CoverActionOps()
          ..files[cover] = oldBytes
          ..files['${_remoteCoverDirectory}001.png'] = oldBytes
          ..onUpload = (_, _) async {
            throw scenario.error;
          };

        var pickCount = 0;
        const picker = MethodChannel('plugins.flutter.io/file_selector');
        final messenger = tester.binding.defaultBinaryMessenger;
        final imageCache = PaintingBinding.instance.imageCache;
        Completer<String>? pendingNotice;
        registerShowMessageHandler((_, message) {
          final notice = pendingNotice;
          if (notice != null && !notice.isCompleted) notice.complete(message);
        });
        addTearDown(() async {
          messenger.setMockMethodCallHandler(picker, null);
          registerShowMessageHandler(
            (context, message) => showToast(context: context, message: message),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          ImageDownloader.cancelAllLoadingImages();
          await runWidgetIo(tester, () async {
            await ImageDownloader.debugFlushImageCacheWrites();
            await CacheManager.resetForTesting();
            await RemoteLibrarySource.resetCacheForTesting();
          });
          RemoteLibrarySource.resetOps();
          ImageDownloader.debugResetSourceImageLoading();
          imageCache.clear();
          imageCache.clearLiveImages();
        });
        await runWidgetIo(tester, () async {
          await RemoteLibrarySource.resetCacheForTesting();
          await CacheManager.resetForTesting();
        });
        CacheManager.debugDisableInitialScan = true;
        RemoteLibrarySource.ops = ops;
        appdata.settings['webdavComicLibrary'] = [
          'https://example.com/dav',
          'user',
          'pass',
        ];
        appdata.settings['webdavComicLibraryPath'] = '/manga/';
        messenger.setMockMethodCallHandler(picker, (call) async {
          // 选择结果释放后会清理临时文件，每次选择都使用独立路径。
          final file = File(
            '${App.cachePath}/uncertain-cover-${pickCount++}.png',
          )..writeAsBytesSync(newBytes);
          return [file.path];
        });
        final original = scenario.error is TimeoutException
            ? _PendingCoverLoad()
            : null;
        ImageDownloader.configureSourceImageLoading(
          thumbnailLoadingConfig: (_, path) => {
            'loadBytes': (CancelToken _) async {
              if (path == cover) await original?.waitForUpdate();
              return ops.files[path]!;
            },
          },
        );

        final diskKeyWithCid = ThumbnailCacheVersion.diskKey(
          cover,
          fixture.sourceKey,
          fixture.comicId,
        );
        final diskKeyWithoutCid = ThumbnailCacheVersion.diskKey(
          cover,
          fixture.sourceKey,
          null,
        );
        await runWidgetIo(tester, () async {
          await CacheManager().writeCache(diskKeyWithCid, oldBytes);
          await CacheManager().writeCache(diskKeyWithoutCid, oldBytes);
        });

        await tester.pumpWidget(fixture.page);
        await _waitForText(tester, 'Read');
        await original?.prepare(tester, cover, diskKeyWithCid);
        await tester.tap(
          find.ancestor(
            of: _cachedCoverWithUrl(cover),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is GestureDetector &&
                  widget.onTap != null &&
                  widget.onLongPress != null,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final oldProvider =
            tester.widget<PhotoView>(find.byType(PhotoView)).imageProvider
                as CachedImageProvider;
        final versionBefore = ThumbnailCacheVersion.of(
          cover,
          fixture.sourceKey,
        );
        await _waitForRenderedRawImage(
          tester,
          find.descendant(
            of: find.byType(PhotoView),
            matching: find.byType(RawImage),
          ),
          expectedWidth: 10,
          expectedHeight: 14,
        );

        final errorNotice = pendingNotice = Completer<String>();
        if (original == null) {
          expect(
            await _decodedImageSize(tester, oldProvider),
            const Size(10, 14),
          );
          await tester.tap(find.byTooltip('Replace cover'));
        } else {
          await original.replace(tester, ops, oldProvider, oldBytes);
        }
        expect(
          await _pumpAsyncWork(tester, errorNotice.future),
          contains('Could not replace cover'),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        // 503/超时不得误判为 remoteUnchanged：版本必须推进，旧内存与磁盘缓存均失效。
        expect(
          ThumbnailCacheVersion.of(cover, fixture.sourceKey),
          isNot(same(versionBefore)),
        );
        expect(imageCache.containsKey(oldProvider), isFalse);
        await runWidgetIo(tester, () async {
          expect(await CacheManager().findCache(diskKeyWithCid), isNull);
          expect(await CacheManager().findCache(diskKeyWithoutCid), isNull);
        });

        final saveButton = find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == 'Save Image',
        );
        void expectUncertainCover() {
          expect(find.byType(PhotoView), findsNothing);
          expect(tester.widget<IconButton>(saveButton).onPressed, isNull);
          expect(find.text('Retry'), findsOneWidget);
        }

        expectUncertainCover();
        if (original != null) {
          // 第二次上传被拒绝，不能据此认定第一次超时的上传也未生效。
          final afterTimeout = ThumbnailCacheVersion.of(
            cover,
            fixture.sourceKey,
          );
          ops.onUpload = (_, remotePath) async {
            throw RemoteLibraryAuthenticationException(
              remotePath,
              statusCode: 403,
            );
          };
          final rejectedNotice = pendingNotice = Completer<String>();
          await tester.tap(find.byTooltip('Replace cover'));
          expect(
            await _pumpAsyncWork(tester, rejectedNotice.future),
            contains('WebDAV authentication or permission failed for $cover'),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            ThumbnailCacheVersion.of(cover, fixture.sourceKey),
            same(afterTimeout),
          );
          expectUncertainCover();
        }

        // 服务端恢复后点击 Retry 可重新查询并恢复查看器与保存能力。
        ops.files[cover] = newBytes;
        await tester.tap(find.text('Retry'));
        final recoveredRawImage = await _waitForRenderedRawImage(
          tester,
          find.descendant(
            of: find.byType(PhotoView),
            matching: find.byType(RawImage),
          ),
          expectedWidth: 24,
          expectedHeight: 30,
        );
        expect(find.byType(PhotoView), findsOneWidget);
        expect(await _firstPixelRgb(tester, recoveredRawImage), (50, 170, 210));
        expect(tester.widget<IconButton>(saveButton).onPressed, isNotNull);
        // Flutter 在 addTearDown 前检查挂起的计时器，需先释放限流冷却订阅。
        await tester.pumpWidget(const SizedBox.shrink());
        await runWidgetIo(tester, RemoteLibrarySource.resetCacheForTesting);
      },
      skip: !isSqliteAvailable(),
    );
  }
}

/// 详情缩略图与原图可能同尺寸。先保留已解码的缩略图，再独立控制原图响应。
class _PendingCoverLoad {
  final _started = Completer<void>();
  final _release = Completer<void>();

  Future<void> waitForUpdate() {
    if (!_started.isCompleted) _started.complete();
    return _release.future;
  }

  Future<void> prepare(
    WidgetTester tester,
    String cover,
    String diskKey,
  ) async {
    await _waitForRenderedRawImage(
      tester,
      find.descendant(
        of: _cachedCoverWithUrl(cover),
        matching: find.byType(RawImage),
      ),
      expectedWidth: 10,
      expectedHeight: 14,
    );
    await runWidgetIo(tester, () => CacheManager().delete(diskKey));
  }

  Future<void> replace(
    WidgetTester tester,
    _CoverActionOps ops,
    CachedImageProvider provider,
    Uint8List bytes,
  ) async {
    await _pumpAsyncWork(tester, _started.future);
    // 原图已经开始读取，恢复两种缓存键的原有测试前提。
    await runWidgetIo(
      tester,
      () => CacheManager().writeCache(provider.diskCacheKey, bytes),
    );
    final uploadStarted = Completer<void>();
    final finishUpload = Completer<void>();
    final upload = ops.onUpload!;
    ops.onUpload = (local, remote) async {
      uploadStarted.complete();
      await finishUpload.future;
      await upload(local, remote);
    };
    try {
      await tester.tap(find.byTooltip('Replace cover'));
      await _pumpAsyncWork(tester, uploadStarted.future);
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.statusForKey(provider).pending, isTrue);
      expect(
        ThumbnailCacheVersion.of(
          provider.url,
          provider.sourceKey,
        ).pendingUpdate,
        isNotNull,
      );
      _release.complete();
      await tester.pump();
      expect(cache.containsKey(provider), isFalse);
      expect(tester.takeException(), isNull);
    } finally {
      ops.onUpload = upload;
      if (!_release.isCompleted) _release.complete();
      finishUpload.complete();
    }
  }
}

Future<RawImage> _waitForRenderedRawImage(
  WidgetTester tester,
  Finder finder, {
  required int expectedWidth,
  required int expectedHeight,
}) async {
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    final elements = finder.evaluate();
    for (final element in elements) {
      final widget = element.widget as RawImage;
      final image = widget.image;
      if (image != null &&
          image.width == expectedWidth &&
          image.height == expectedHeight) {
        return widget;
      }
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  final found = finder.evaluate().map((e) {
    final imgObj = (e.widget as RawImage).image;
    return imgObj == null ? 'null' : '${imgObj.width}x${imgObj.height}';
  }).toList();
  fail(
    'Timed out waiting for RawImage ${expectedWidth}x$expectedHeight (found: $found)',
  );
}

Future<(int, int, int)> _firstPixelRgb(
  WidgetTester tester,
  RawImage rawImage,
) async {
  final byteData = await tester.runAsync(
    () => rawImage.image!.toByteData(format: ImageByteFormat.rawRgba),
  );
  final bytes = byteData!.buffer.asUint8List();
  return (bytes[0], bytes[1], bytes[2]);
}

Future<void> _waitForFile(WidgetTester tester, File file) async {
  for (var i = 0; i < 100 && !file.existsSync(); i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  expect(file.existsSync(), isTrue, reason: 'Expected file ${file.path}');
}

Finder _cachedCoverWithUrl(String path) => find.byWidgetPredicate(
  (widget) => switch (widget) {
    AnimatedImage(
      image: ResizeImage(imageProvider: CachedImageProvider(:final url)),
    ) =>
      url == path,
    _ => false,
  },
);

Finder _rawCoverWithWidth(int width) => find.byWidgetPredicate(
  (widget) => widget is RawImage && widget.image?.width == width,
);

Rect _paintedImageRect(WidgetTester tester, Finder finder) {
  final raw = tester.widget<RawImage>(finder);
  final bounds = tester.renderObject<RenderBox>(finder);
  final image = raw.image!;
  final fitted = applyBoxFit(
    raw.fit ?? BoxFit.scaleDown,
    Size(image.width / raw.scale, image.height / raw.scale),
    bounds.size,
  );
  final rect = Alignment.center.inscribe(
    fitted.destination,
    Offset.zero & bounds.size,
  );
  return Rect.fromPoints(
    bounds.localToGlobal(rect.topLeft),
    bounds.localToGlobal(rect.bottomRight),
  );
}

Future<Size> _decodedImageSize(
  WidgetTester tester,
  ImageProvider provider,
) async {
  final result = Completer<Size>();
  final stream = provider.resolve(ImageConfiguration.empty);
  final listener = ImageStreamListener((info, _) {
    final size = Size(
      info.image.width.toDouble(),
      info.image.height.toDouble(),
    );
    info.dispose();
    if (!result.isCompleted) result.complete(size);
  }, onError: result.completeError);
  stream.addListener(listener);
  try {
    return await _pumpAsyncWork(tester, result.future);
  } finally {
    stream.removeListener(listener);
  }
}

class _GatedCoverImage extends BaseImageProvider<_GatedCoverImage> {
  _GatedCoverImage(this.bytes);

  final Uint8List bytes;
  final fullImage = Completer<void>();
  int _loads = 0;

  @override
  String get key => 'test-cover:${identityHashCode(this)}';

  @override
  Future<_GatedCoverImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    if (++_loads > 1) await fullImage.future;
    checkStop();
    return bytes;
  }
}

Future<_ComicDetailsFixture> _createFixture(
  WidgetTester tester, {
  required bool grouped,
  bool reordered = false,
  bool duplicateChapterId = false,
  bool chapterless = false,
  bool includeThirdChapter = false,
  bool withChapterComments = false,
  bool scripted = false,
  LoadRecommendationsFunc? loadRecommendations,
  LikeOrUnlikeComicFunc? like,
  ArchiveDownloader? archive,
  StarRatingFunc? rating,
  FavoriteData? favoriteData,
  String? sourceKey,
  Future<Res<ComicDetails>> Function(String id)? loadComicDetails,
}) async {
  final previousSettings =
      jsonDecode(jsonEncode(appdata.toJson()['settings']))
          as Map<String, dynamic>;
  final previousImplicit = Map<String, dynamic>.from(appdata.implicitData);
  final previousHistory = HistoryManager.cache;
  final previousFavorites = LocalFavoritesManager.cache;
  final previousDataPath = _currentAppPath(cache: false);
  final previousCachePath = _currentAppPath(cache: true);
  final previousLogMuted = Log.isMuted;
  final previousDisableWindowCloseHandler =
      DataSync.debugDisableWindowCloseHandler;
  final temporary = Directory.systemTemp.createTempSync(
    'comic-details-history-',
  );
  final effectiveSourceKey =
      sourceKey ??
      'comic_details_history_${DateTime.now().microsecondsSinceEpoch}';
  final comicId = grouped ? 'grouped-comic' : 'flat-comic';
  final imageBytes = img.encodePng(img.Image(width: 100, height: 160));
  final imageUrls = <String>[];
  for (var page = 1; page <= 4; page++) {
    final imageFile = File('${temporary.path}/page-$page.png')
      ..writeAsBytesSync(imageBytes);
    imageUrls.add('file://${imageFile.path}');
  }
  final chapterData = chapterless
      ? null
      : duplicateChapterId
      ? <String, dynamic>{
          'Group One': {
            'duplicate-chapter': 'Duplicate Chapter One',
            'g1b': 'Group One Chapter B',
          },
          'Group Two': {
            'duplicate-chapter': 'Duplicate Chapter Two',
            'g2b': 'Group Two Chapter B',
          },
        }
      : grouped
      ? <String, dynamic>{
          'Group One': {
            'g1a': 'Group One Chapter A',
            'g1b': 'Group One Chapter B',
          },
          'Group Two': {
            'g2a': 'Group Two Chapter A',
            'g2b': 'Group Two Chapter B',
          },
        }
      : includeThirdChapter
      ? reordered
            ? <String, dynamic>{
                'c2': 'Chapter Two',
                'c1': 'Chapter One',
                'c3': 'Chapter Three',
              }
            : <String, dynamic>{
                'c1': 'Chapter One',
                'c2': 'Chapter Two',
                'c3': 'Chapter Three',
              }
      : reordered
      ? <String, dynamic>{'c2': 'Chapter Two', 'c1': 'Chapter One'}
      : <String, dynamic>{'c1': 'Chapter One', 'c2': 'Chapter Two'};
  final details = ComicDetails.fromJson({
    'title': 'Fixture Comic',
    'subtitle': 'Fixture Author',
    'cover': imageUrls.first,
    'description': '',
    'tags': <String, dynamic>{},
    'chapters': chapterData,
    'thumbnails': imageUrls,
    'sourceKey': effectiveSourceKey,
    'comicId': comicId,
    if (like != null) 'isLiked': false,
    if (rating != null) 'stars': 4.0,
    'maxPage': 4,
  });
  final requestedChapterIds = <String>[];
  final source = _comicSource(
    sourceKey: effectiveSourceKey,
    scripted: scripted,
    loadRecommendations: loadRecommendations,
    details: details,
    imageUrls: imageUrls,
    requestedChapterIds: requestedChapterIds,
    like: like,
    archive: archive,
    rating: rating,
    favoriteData: favoriteData,
    loadComicDetails: loadComicDetails,
    chapterCommentsLoader: withChapterComments
        ? (comicId, epId, page, replyTo) async =>
              const Res(<Comment>[], subData: 1)
        : null,
  );
  if (rating != null) source.data['account'] = ['user', 'test'];
  ComicSourceManager().add(source);

  App.dataPath = temporary.path;
  App.cachePath = temporary.path;
  final settings = appdata.settings;
  settings['webdav'] = <String>[];
  appdata.implicitData
    ..clear()
    ..addAll({'webdavSyncMode': 'manual', 'webdavAutoSync': false});
  settings['language'] = 'en-US';
  settings['readerMode'] = 'galleryLeftToRight';
  settings['autoReaderMode'] = false;
  settings['readerScreenPicNumberForPortrait'] = 1;
  settings['readerScreenPicNumberForLandscape'] = 1;
  settings['comicSpecificSettings'] = <String, Map<String, dynamic>>{};
  settings['deviceSpecificSettings'] = <String, dynamic>{};
  settings['enableCustomImageProcessing'] = false;
  settings['enableClockAndBatteryInfoInReader'] = false;
  settings['showPageNumberInReader'] = false;
  settings['showChapterComments'] = withChapterComments;
  settings['showChapterCommentsAtEnd'] = withChapterComments;
  settings['showSystemStatusBar'] = false;
  settings['historyRetentionDays'] = 0;
  settings['reverseChapterOrder'] = false;
  Log.isMuted = true;
  DataSync.resetForTesting();
  DataSync.debugDisableWindowCloseHandler = true;
  LocalFavoritesManager.cache = _TestFavorites();
  HistoryManager.cache = null;
  LocalManager.resetForTesting();
  LocalManager.debugSkipComicSourceInit = true;

  final histories = HistoryManager();
  await tester.runAsync(() async {
    final comicsDirectory = Directory('${temporary.path}/comics')
      ..createSync(recursive: true);
    File(
      '${temporary.path}/local_path',
    ).writeAsStringSync(comicsDirectory.path);
    await histories.init();
    await LocalManager().init();
  });
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('flutter_memory_info'),
    (call) async => 1 << 30,
  );
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('window_manager'),
    (call) async {
      if (call.method == 'isMaximized') return false;
      throw MissingPluginException('Unexpected window call: ${call.method}');
    },
  );

  final fixture = _ComicDetailsFixture(
    sourceKey: effectiveSourceKey,
    comicId: comicId,
    details: details,
    histories: histories,
    imageUrls: imageUrls,
    requestedChapterIds: requestedChapterIds,
  );
  addTearDown(() async {
    try {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await _pumpAsyncWork(tester, histories.flushReadingProgress());
      // Reader disposal can enqueue read-duration/progress work; drain the
      // history queue after that producer has settled.
      await _pumpAsyncWork(tester, histories.flushReadingProgress());
      await _pumpAsyncWork(tester, histories.waitForAsyncWrites());
      await _pumpAsyncWork(tester, appdata.saveData(false));
    } finally {
      ComicSourceManager().remove(effectiveSourceKey);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter_memory_info'),
        null,
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('window_manager'),
        null,
      );
      LocalManager.resetForTesting();
      try {
        histories.close();
      } finally {
        DataSync.resetForTesting();
        HistoryManager.cache = previousHistory;
        LocalFavoritesManager.cache = previousFavorites;
        DataSync.debugDisableWindowCloseHandler =
            previousDisableWindowCloseHandler;
        Log.isMuted = previousLogMuted;
        (appdata.toJson()['settings'] as Map)
          ..clear()
          ..addAll(previousSettings);
        App.dataPath = previousDataPath ?? Directory.systemTemp.path;
        App.cachePath = previousCachePath ?? Directory.systemTemp.path;
        appdata.implicitData
          ..clear()
          ..addAll(previousImplicit);
        if (temporary.existsSync()) {
          await tester.runAsync(() => temporary.delete(recursive: true));
        }
      }
    }
  });
  return fixture;
}

String? _currentAppPath({required bool cache}) {
  try {
    return cache ? App.cachePath : App.dataPath;
  } catch (_) {
    return null;
  }
}

ComicSource _comicSource({
  required String sourceKey,
  bool scripted = false,
  LoadRecommendationsFunc? loadRecommendations,
  required ComicDetails details,
  required List<String> imageUrls,
  required List<String> requestedChapterIds,
  ChapterCommentsLoader? chapterCommentsLoader,
  LikeOrUnlikeComicFunc? like,
  ArchiveDownloader? archive,
  StarRatingFunc? rating,
  FavoriteData? favoriteData,
  SearchPageData? searchPageData,
  Future<Res<ComicDetails>> Function(String id)? loadComicDetails,
}) => ComicSource(
  'Comic details test source',
  sourceKey,
  null,
  null,
  null,
  favoriteData,
  const [],
  searchPageData,
  null,
  loadComicDetails ?? ((id) async => Res(details)),
  (id, next) async => const Res(<String>[]),
  (id, ep) async {
    requestedChapterIds.add(ep ?? 'single');
    return Res(imageUrls);
  },
  null,
  null,
  scripted ? 'details.js' : '',
  '',
  '1.0.0',
  null,
  null,
  chapterCommentsLoader,
  null,
  like,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  false,
  false,
  rating,
  archive,
  loadRecommendations: loadRecommendations,
);

class _ComicDetailsFixture {
  const _ComicDetailsFixture({
    required this.sourceKey,
    required this.comicId,
    required this.details,
    required this.histories,
    required this.imageUrls,
    required this.requestedChapterIds,
  });

  final String sourceKey;
  final String comicId;
  final ComicDetails details;
  final HistoryManager histories;
  final List<String> imageUrls;
  final List<String> requestedChapterIds;
  ComicType get type => ComicType.fromKey(sourceKey);

  History makeHistory({required int ep, required int page, int? group}) =>
      History.fromModel(
        model: details,
        ep: ep,
        page: page,
        group: group,
        readChapters: <String>{},
      );

  ReadingCatalog get readingCatalog =>
      readingCatalogFromComicChapters(details.chapters)!;

  Widget get page => withHome(ComicPage(id: comicId, sourceKey: sourceKey));

  Widget withHome(Widget home) => MaterialApp(
    navigatorKey: App.rootNavigatorKey,
    builder: (context, child) => WindowFrame(child!),
    home: home,
  );
}

SyncRecords _syncRecords(
  _ComicDetailsFixture fixture, {
  required int ep,
  required int page,
  required int? group,
  bool reread = false,
}) {
  final typeValue = fixture.type.value;
  final chapterKey = group == null ? '$ep' : '$group-$ep';
  final catalog = fixture.readingCatalog;
  var readingProgress = ReadingProgress.seed(
    ReadingPosition(ep: ep, page: reread ? 3 : page, group: group),
    time: 1700000000000,
    catalog: catalog,
  );
  if (reread) {
    readingProgress = readingProgress.record(
      ReadingPosition(ep: ep, page: page, group: group),
      source: ReadingNavigationSource.userBackward,
      newRoundId: _testRoundId,
      catalog: catalog,
    );
  }
  final metadata = <String, Object?>{
    'title': fixture.details.title,
    'subtitle': fixture.details.subTitle ?? '',
    'cover': fixture.details.cover,
    'maxPage': 4,
    'readDurationMs': 0,
  };
  final records = <String, Map<String, Object?>>{
    syncRecordKey('history', [fixture.comicId, typeValue]): {
      ...metadata,
      'readingProgress': readingProgress.toJson(),
    },
    syncRecordKey('historyChapter', [fixture.comicId, typeValue, chapterKey]): {
      'comicId': fixture.comicId,
      'typeValue': typeValue,
      'chapter': chapterKey,
      'title': fixture.details.title,
      'subtitle': fixture.details.subTitle ?? '',
      'cover': fixture.details.cover,
      'maxPage': 4,
    },
  };
  return records;
}

Future<void> _waitForText(WidgetTester tester, String text) async {
  final target = find.textContaining(text);
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    if (target.evaluate().isNotEmpty) return;
  }
  expect(target, findsOneWidget);
}

// Isolate writes complete through fake-zone callbacks. Drive those callbacks
// with frames; use runAsync only to let the real I/O make progress.
Future<T> _pumpAsyncWork<T>(WidgetTester tester, Future<T> work) async {
  late T result;
  var completed = false;
  Object? error;
  StackTrace? errorStack;
  work.then<void>(
    (value) {
      result = value;
      completed = true;
    },
    onError: (Object failure, StackTrace stack) {
      error = failure;
      errorStack = stack;
      completed = true;
    },
  );
  final clock = Stopwatch()..start();
  while (!completed && clock.elapsed < const Duration(seconds: 10)) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
  }
  clock.stop();
  expect(completed, isTrue, reason: 'Timed out waiting for async history work');
  if (error != null) {
    Error.throwWithStackTrace(error!, errorStack!);
  }
  return result;
}

Future<ReaderState> _waitForReaderRoute(
  WidgetTester tester, {
  String? comicId,
}) async {
  final reader = find.byWidgetPredicate(
    (widget) => widget is Reader && (comicId == null || widget.cid == comicId),
  );
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    if (reader.evaluate().isNotEmpty &&
        ModalRoute.of(tester.element(reader))?.animation?.isCompleted == true) {
      return tester.state<ReaderState>(reader);
    }
  }
  expect(reader, findsOneWidget);
  fail('Reader navigation did not finish');
}

Future<void> _waitForReader(
  WidgetTester tester,
  ReaderState reader,
  int page,
) async {
  final visiblePage = _visibleReaderPage(page);
  for (var i = 0; i < 100; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    if (reader.images != null && visiblePage.evaluate().isNotEmpty) return;
  }
  expect(reader.images, isNotNull);
  expect(visiblePage, findsWidgets);
}

Finder _visibleReaderPage(int page) {
  final comicImage = find.byWidgetPredicate((widget) {
    if (widget is! ComicImage) return false;
    final provider = widget.image;
    return provider is ReaderImageProvider && provider.page == page;
  });
  return find.descendant(
    of: comicImage,
    matching: find.byWidgetPredicate(
      (widget) => widget is RawImage && widget.image != null,
    ),
  );
}

Future<void> _scrollUntilVisible(WidgetTester tester, Finder target) async {
  final scrollable = find
      .descendant(
        of: find.byType(CustomScrollView).first,
        matching: find.byType(Scrollable),
      )
      .first;
  await tester.scrollUntilVisible(target, 300, scrollable: scrollable);
  await Scrollable.ensureVisible(tester.element(target), alignment: 0.5);
  await tester.pumpAndSettle();
}

Future<void> _popReader(
  WidgetTester tester,
  _ComicDetailsFixture fixture,
) async {
  App.rootNavigatorKey.currentState!.pop();
  await tester.pumpAndSettle();
  await _pumpAsyncWork(tester, fixture.histories.flushReadingProgress());
  await tester.pump();
}

class _TestFavorites extends ChangeNotifier implements LocalFavoritesManager {
  @override
  List<FavoriteFolder> get folders => [];

  @override
  List<String> find(String id, ComicType type) => [];

  @override
  void saveUpdateState(
    String id,
    ComicType type,
    ComicUpdateState state, {
    int? checkedAt,
    bool notify = true,
  }) {}

  @override
  List<String> get folderNames => [];

  final replacements = <(String, ComicType, String)>[];

  @override
  void replaceComic(
    String id,
    ComicType type,
    FavoriteItem replacement, {
    ComicUpdateSnapshot? updateSnapshot,
  }) {
    replacements.add((id, type, replacement.id));
  }

  @override
  bool hasNewUpdate(String id, ComicType type, [String? folder]) => false;

  @override
  bool isExist(String id, ComicType type) => false;

  @override
  ComicUpdateState getUpdateState(String id, ComicType type) =>
      const ComicUpdateState.empty();

  @override
  void onRead(String id, ComicType type) {}

  @override
  void updateCover(String id, ComicType type, String cover) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MetadataRetryOps implements RemoteLibraryOps {
  String? metadata;

  @override
  Future<void> test(RemoteLibraryConfig config) async {}

  @override
  Future<List<RemoteLibraryEntry>> readDir(
    RemoteLibraryConfig config,
    String remotePath, {
    bool refresh = false,
  }) async => [
    const RemoteLibraryEntry(name: '001.jpg', isDirectory: false),
    if (metadata != null)
      const RemoteLibraryEntry(name: 'metadata.json', isDirectory: false),
  ];

  @override
  Future<RemoteLibraryTextFile> readText(
    RemoteLibraryConfig config,
    String remotePath,
  ) async => RemoteLibraryTextFile(content: metadata!, eTag: '"metadata-v1"');

  @override
  Future<RemoteLibraryWriteResult> writeText(
    RemoteLibraryConfig config,
    String remotePath,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) async {
    if (createOnly && metadata != null) {
      throw RemoteLibraryPreconditionFailedException(remotePath);
    }
    metadata = content;
    return const RemoteLibraryWriteResult(eTag: '"metadata-v1"');
  }
}

class _CoverActionOps extends Fake
    implements RemoteLibraryOps, RemoteLibraryFileTransferOps {
  final files = <String, Uint8List>{};
  Future<void> Function(String localPath, String remotePath)? onUpload;
  Future<List<RemoteLibraryEntry>> Function(String remotePath, bool refresh)?
  onReadDir;

  @override
  Future<List<RemoteLibraryEntry>> readDir(
    RemoteLibraryConfig config,
    String remotePath, {
    bool refresh = false,
  }) async {
    if (onReadDir case final custom?) {
      return custom(remotePath, refresh);
    }
    if (remotePath == '/manga/') {
      return const [
        RemoteLibraryEntry(
          name: 'flat-comic',
          isDirectory: true,
          eTag: 'directory',
        ),
      ];
    }
    expect(remotePath, _remoteCoverDirectory);
    return [
      for (final entry in files.entries)
        RemoteLibraryEntry(
          name: entry.key.substring(remotePath.length),
          isDirectory: false,
          size: entry.value.length,
          eTag: 'file-${entry.value.length}',
        ),
    ];
  }

  @override
  Future<void> uploadFile(
    RemoteLibraryConfig config,
    String localPath,
    String remotePath,
  ) async {
    if (onUpload case final custom?) {
      await custom(localPath, remotePath);
      return;
    }
    files[remotePath] = await File(localPath).readAsBytes();
  }

  @override
  Future<void> deleteFile(RemoteLibraryConfig config, String remotePath) async {
    if (files.remove(remotePath) == null) throw StateError('文件不存在 $remotePath');
  }
}
