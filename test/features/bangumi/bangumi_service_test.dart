import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/opencc.dart';
import 'package:venera_plus/network/request_scope.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(OpenCC.init);

  late FakeBangumiGateway gateway;
  late BangumiService service;
  var saveCount = 0;

  setUp(() {
    appdata.settings['bangumiAccessToken'] = '';
    appdata.settings['bangumiServer'] = bangumiOfficialServer.apiUrl;
    appdata.settings['bangumiUsername'] = '';
    appdata.settings['bangumiAutoSyncEnabled'] = true;
    appdata.settings['bangumiBindings'] = <String, dynamic>{};
    configureBangumiBindingMetadataHandler(null);
    gateway = FakeBangumiGateway();
    service = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => saveCount++,
    );
    saveCount = 0;
  });

  test(
    'source replacement copies the binding locally with automatic chapter parsing',
    () async {
      setBinding(binding());
      await service.copyBindingToSource(
        sourceKey: 'source',
        comicId: 'comic',
        targetSourceKey: 'target',
        targetComicId: 'replacement',
      );
      final copied = service.bindingFor('target', 'replacement')!;
      expect(copied.subjectId, 42);
      expect(copied.rating, 6);
      expect(copied.lastRemoteEpisode, 12);
      expect(copied.progressMode, BangumiProgressMode.auto);
      expect(service.bindingFor('source', 'comic'), binding());
      expect(gateway.operationCalls, isEmpty);
      expect(saveCount, 1);
    },
  );

  test('source replacement keeps an existing target binding', () async {
    final target = binding().copyWith(
      sourceKey: 'target',
      comicId: 'replacement',
      subjectId: 99,
    );
    setBindings([binding(), target]);
    await service.copyBindingToSource(
      sourceKey: 'source',
      comicId: 'comic',
      targetSourceKey: 'target',
      targetComicId: 'replacement',
    );
    expect(service.bindingFor('target', 'replacement'), target);
    expect(saveCount, 0);
  });

  test(
    'failed binding persistence leaves both source relationships intact',
    () async {
      setBinding(binding());
      final failing = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        saveSettings: () async => throw StateError('save failed'),
      );
      await expectLater(
        failing.copyBindingToSource(
          sourceKey: 'source',
          comicId: 'comic',
          targetSourceKey: 'target',
          targetComicId: 'replacement',
        ),
        throwsStateError,
      );
      expect(failing.bindingFor('target', 'replacement'), isNull);
      expect(failing.bindingFor('source', 'comic'), binding());
    },
  );

  test('connect verifies then saves token and username', () async {
    gateway.user = const BangumiUser('alice', 'Alice');

    final user = await service.connect('  token  ');

    expect(user, const BangumiUser('alice', 'Alice'));
    expect(appdata.settings['bangumiAccessToken'], 'token');
    expect(appdata.settings['bangumiUsername'], 'alice');
    expect(gateway.currentUserCalls, 1);
    expect(saveCount, 1);
    expect(service.isConnected, isTrue);
  });

  test('failed connect does not replace an existing connection', () async {
    appdata.settings['bangumiAccessToken'] = 'old-token';
    appdata.settings['bangumiUsername'] = 'old-user';
    gateway.currentUserError = StateError('invalid token');

    await expectLater(service.connect('new-token'), throwsStateError);

    expect(appdata.settings['bangumiAccessToken'], 'old-token');
    expect(appdata.settings['bangumiUsername'], 'old-user');
    expect(saveCount, 0);
  });

  test(
    'switching API servers during connection verification does not save an old response',
    () async {
      gateway.currentUserBlocker = Completer<void>();
      final connecting = service.connect('token');
      final expectation = expectLater(connecting, throwsA(anything));
      await pumpEventQueue();
      appdata.settings['bangumiServer'] = bangumiPresetServers[1].apiUrl;
      gateway.currentUserBlocker!.complete();
      await expectation;
      expect(appdata.settings['bangumiAccessToken'], isEmpty);
      expect(saveCount, 0);
    },
  );

  test(
    'switching API servers prevents a pending progress edit from writing through the old server',
    () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 1);
      gateway.getCollectionBlocker = Completer<void>();
      final editing = service.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: BangumiProgressField.episode,
        progress: 12,
        rating: null,
        allowDecrease: false,
      );
      final expectation = expectLater(editing, throwsA(anything));
      await pumpEventQueue();
      appdata.settings['bangumiServer'] = bangumiPresetServers[1].apiUrl;
      gateway.getCollectionBlocker!.complete();
      await expectation;
      expect(gateway.patchFields, isEmpty);
      expect(saveCount, 0);
    },
  );

  test('connect restores an existing connection when saving fails', () async {
    appdata.settings['bangumiAccessToken'] = 'old-token';
    appdata.settings['bangumiUsername'] = 'old-user';
    final savingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => throw StateError('save failed'),
    );

    await expectLater(savingService.connect('new-token'), throwsStateError);

    expect(appdata.settings['bangumiAccessToken'], 'old-token');
    expect(appdata.settings['bangumiUsername'], 'old-user');
  });

  test('disconnect clears connection but retains bindings', () async {
    appdata.settings['bangumiAccessToken'] = 'token';
    appdata.settings['bangumiUsername'] = 'alice';
    final key = bangumiBindingKey('source', 'comic');
    appdata.settings['bangumiBindings'] = {key: binding().toJson()};

    await service.disconnect();

    expect(appdata.settings['bangumiAccessToken'], '');
    expect(appdata.settings['bangumiUsername'], '');
    expect(service.bindingFor('source', 'comic'), isNotNull);
    expect(saveCount, 1);
  });

  test('disconnect restores the connection when saving fails', () async {
    appdata.settings['bangumiAccessToken'] = 'token';
    appdata.settings['bangumiUsername'] = 'alice';
    final savingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => throw StateError('save failed'),
    );

    await expectLater(savingService.disconnect(), throwsStateError);

    expect(appdata.settings['bangumiAccessToken'], 'token');
    expect(appdata.settings['bangumiUsername'], 'alice');
  });

  test(
    'search and subject lookup delegate through the current connection',
    () async {
      appdata.settings['bangumiAccessToken'] = 'token';
      appdata.settings['bangumiUsername'] = 'alice';
      gateway.searchResults = [subject()];
      gateway.subjects[42] = subject();

      final results = await service.searchSubjects('keyword');
      final result = await service.getSubject(42);

      expect(results, hasLength(1));
      expect(results.single.id, 42);
      expect(result.id, 42);
      expect(gateway.searchKeywords, ['keyword']);
      expect(gateway.subjectCalls, [42]);
    },
  );

  test(
    'interactive requests overtake queued chapter and metadata work',
    () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection();
      final firstSearch = Completer<void>();
      gateway.searchBlockers['metadata-1'] = firstSearch;

      final firstMetadata = service.matchSubjectForMetadata('metadata-1');
      await pumpEventQueue();
      final secondMetadata = service.matchSubjectForMetadata('metadata-2');
      final chapter = service.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 2 话',
      );
      final interactive = service.searchSubjects('interactive');
      firstSearch.complete();
      await Future.wait([firstMetadata, secondMetadata, chapter, interactive]);

      expect(gateway.operationCalls, [
        'search:metadata-1',
        'search:interactive',
        'collection:42',
        'search:metadata-2',
      ]);
    },
  );

  test('取消排队中的刮削后跳过请求，不影响占用队列的查询', () async {
    connectSettings();
    final blocker = Completer<void>();
    gateway.searchBlockers['active'] = blocker;
    final active = service.searchSubjects('active');
    final scope = RequestScope();
    addTearDown(scope.dispose);
    final cancelled = expectLater(
      scope.run(
        () => service.matchSubjectForMetadata('queued', interactive: true),
      ),
      throwsA(isA<RequestCancelled>()),
    );
    await pumpEventQueue();
    expect(gateway.searchKeywords, ['active']);
    scope.cancel();
    await cancelled;
    blocker.complete();
    await active;
    await pumpEventQueue();
    expect(gateway.searchKeywords, ['active']);
  });

  test('取消执行中的刮削释放队列，迟到的搜索结果不会引发后续查询', () async {
    connectSettings();
    const title = '女儿的朋友';
    final blocker = Completer<void>();
    gateway.searchBlockers[title] = blocker;
    gateway.searchResults = [subject(title: title)];
    final scope = RequestScope();
    addTearDown(scope.dispose);
    final cancelled = expectLater(
      scope.run(
        () => service.matchSubjectForMetadata(title, interactive: true),
      ),
      throwsA(isA<RequestCancelled>()),
    );
    await pumpEventQueue();
    expect(gateway.searchKeywords, [title]);
    final next = service.searchSubjects('next');
    scope.cancel();
    await cancelled;
    await pumpEventQueue();
    expect(gateway.searchKeywords, [title, 'next']);
    blocker.complete();
    await next;
    await pumpEventQueue();
    expect(gateway.searchKeywords, [title, 'next']);
    expect(gateway.subjectCalls, isEmpty);
  });

  test(
    'metadata matching strips author suffix and requires an exact title',
    () async {
      connectSettings();
      gateway.searchResults = [
        const BangumiSubject(
          id: 42,
          title: 'Cat\'s Eye',
          originalTitle: 'キャッツ・アイ',
          coverUrl: 'cover',
          totalEpisodes: 24,
          totalVolumes: 4,
        ),
      ];
      gateway.subjects[42] = const BangumiSubject(
        id: 42,
        title: 'Cat\'s Eye',
        originalTitle: 'キャッツ・アイ',
        coverUrl: 'cover',
        totalEpisodes: 24,
        totalVolumes: 4,
        authors: ['Author'],
        tags: ['Manga'],
      );

      final result = await service.matchSubjectForMetadata(
        'Cats Eye 作者：[Author]',
      );

      expect(result?.id, 42);
      expect(result?.authors, ['Author']);
      expect(gateway.searchKeywords, ['Cats Eye']);
      expect(gateway.subjectCalls, [42]);
    },
  );

  test('metadata matching removes known release annotations', () async {
    connectSettings();
    gateway.searchResults = [
      const BangumiSubject(
        id: 42,
        title: 'Cat\'s Eye',
        originalTitle: 'キャッツ・アイ',
        coverUrl: 'cover',
        totalEpisodes: 24,
        totalVolumes: 4,
      ),
    ];
    gateway.subjects[42] = const BangumiSubject(
      id: 42,
      title: 'Cat\'s Eye',
      originalTitle: 'キャッツ・アイ',
      coverUrl: 'cover',
      totalEpisodes: 24,
      totalVolumes: 4,
      authors: ['Author'],
    );

    for (final directoryTitle in [
      'Cats Eye 作者：[Author][Chinese]',
      'Cats Eye 语言：[Chinese]',
      'Cats Eye 版本[无修正]',
      'Cats Eye[DL版]',
      'Cats Eye 汉化者：[某汉化组]',
      'Cats Eye 作者：[Author][Chinese][无修正][DL版] 汉化者：[某汉化组]',
    ]) {
      expect((await service.matchSubjectForMetadata(directoryTitle))?.id, 42);
    }

    expect(gateway.searchKeywords, List.filled(6, 'Cats Eye'));
  });

  test(
    'metadata matching preserves unrecognized bracketed title content',
    () async {
      connectSettings();
      gateway.searchResults = [subject(title: 'Work[Special] Volume 1')];
      gateway.subjects[42] = gateway.searchResults.single;
      expect(
        (await service.matchSubjectForMetadata('Work[Special] Volume 1'))?.id,
        42,
      );
      gateway.searchResults = [subject(title: 'Work')];
      gateway.subjects[42] = gateway.searchResults.single;
      expect(
        await service.matchSubjectForMetadata('Work[Special][Author]'),
        isNull,
      );
    },
  );

  test('stripping unknown suffixes requires a unique author match', () async {
    connectSettings();
    const title = '[作者甲] 星河纪行 [中国語] [自定义注记] [DL版]';
    final correct = subject(title: '星河纪行', authors: ['作者甲']);
    final wrongAuthor = subject(id: 43, title: '星河纪行', authors: ['作者乙']);
    final sameAuthor = subject(id: 44, title: '星河纪行', authors: ['作者甲']);
    gateway.subjects.addAll({
      for (final candidate in [correct, wrongAuthor, sameAuthor])
        candidate.id: candidate,
    });

    for (final (results, expectedId) in [
      ([wrongAuthor, correct], correct.id),
      ([wrongAuthor], null),
      ([correct, sameAuthor], null),
    ]) {
      gateway.searchResults = results;
      final matched = await service.matchSubjectForMetadata(
        title,
        directoryTitle: title,
        fileNames: ['$title.zip'],
      );
      expect(matched?.id, expectedId);
    }
  });

  test(
    'metadata search uses the cleaned title and verifies extracted tags',
    () async {
      connectSettings();
      const fileName = '［归档］【作者甲】星河航路[临时注记]番外[译本标记]';
      const keyword = '星河航路 番外';
      final correct = subject(title: '星河航路番外');
      final wrong = subject(id: 43, title: '星河航路番外', authors: ['作者甲工作室']);
      gateway.subjects.addAll({correct.id: correct, wrong.id: wrong});
      gateway.persons[correct.id] = const [
        BangumiSubjectPerson(name: '作者甲', relation: '作画'),
      ];
      gateway.persons[wrong.id] = const [
        BangumiSubjectPerson(name: '作者甲', relation: '出版社'),
      ];
      gateway.searchResultsByKeyword[keyword] = [wrong, correct];

      final matched = await service.matchSubjectForMetadata(
        fileName,
        directoryTitle: fileName,
        fileNames: ['$fileName.zip', '临时页面[同步标记]_01.pdf'],
      );
      expect(gateway.searchKeywords.first, keyword);
      expect(matched?.id, correct.id);

      gateway.searchResultsByKeyword[keyword] = [wrong];
      final unmatched = await service.matchSubjectForMetadata(
        fileName,
        directoryTitle: fileName,
        fileNames: ['$fileName.zip'],
      );
      expect(unmatched, isNull);
    },
  );

  test('metadata matching prefers the official bracketed title', () async {
    connectSettings();
    final mainWork = subject(title: '群星', authors: ['作者甲']);
    final sequel = subject(id: 43, title: '群星[续篇]', authors: ['作者甲']);
    gateway.subjects.addAll({mainWork.id: mainWork, sequel.id: sequel});
    gateway.searchResultsByKeyword.addAll({
      '群星': [mainWork],
      '群星[续篇]': [sequel],
    });

    final matched = await service.matchSubjectForMetadata(
      '[归档][作者甲] 群星[续篇][译本标记]',
    );
    expect(gateway.searchKeywords.first, '群星');
    expect(gateway.searchKeywords, contains('群星[续篇]'));
    expect(matched?.id, sequel.id);
  });

  test('outer tags preserve formal parentheses and volume numbers', () async {
    connectSettings();
    final book = subject(title: '猫之眼', authors: ['北条司']);
    final special = subject(id: 43, title: '猫之眼 (特辑)', authors: ['北条司']);
    final volume = subject(id: 44, title: '猫之眼 (1)', authors: ['北条司']);
    for (final candidate in [book, special, volume]) {
      gateway.subjects[candidate.id] = candidate;
      gateway.searchResultsByKeyword[candidate.title] = [candidate];
    }

    final matched = await service.matchSubjectForMetadata(
      '(归档批次) [北条司] 猫之眼 (特辑) (电子扫描)',
    );
    expect(matched?.id, special.id);
    expect(gateway.searchKeywords, containsAll([book.title, special.title]));
    expect(
      (await service.matchSubjectForMetadata('猫之眼 (1) [北条司]'))?.id,
      volume.id,
    );
    gateway.searchResultsByKeyword.remove(volume.title);
    expect(await service.matchSubjectForMetadata('猫之眼 (1) [北条司]'), isNull);
  });

  test(
    'archive names from the library match after release tag cleanup',
    () async {
      connectSettings();
      for (final (stem, title, author) in [
        (
          '[砂漠] 俺は屑だからこそ救われる権利がある！ + 4Pリーフレット [中国翻訳]',
          '俺は屑だからこそ救われる権利がある!',
          '砂漠',
        ),
        ('[綺堂無一] 交尾ごっこ[中文通譯]', '交尾ごっこ', '綺堂無一'),
        ('(一般コミック) 交尾ごっこ【書房通譯】', '交尾ごっこ', '綺堂無一'),
        (
          '[関谷あさみ] ラフスケッチ + メロンブックス限定小冊子 + とらのあな限定小冊子 [中国翻訳]',
          'ラフスケッチ',
          '関谷あさみ',
        ),
        ('[雪雨こん] ちゅこちゅこ むちゅー [中国翻訳] [篆儀通文書坊漢化]', 'ちゅこちゅこ むちゅー', '雪雨こん'),
        (
          '(COMIC1☆20) ちゅこちゅこ・むちゅー (篆儀通文書坊漢化) [繁體中文] [電子版]',
          'ちゅこちゅこ・むちゅー',
          '雪雨こん',
        ),
      ]) {
        final book = subject(title: title, authors: [author]);
        gateway.subjects[book.id] = book;
        gateway.searchResultsByKeyword
          ..clear()
          ..[title] = [book];
        gateway.searchKeywords.clear();
        final matched = await service.matchSubjectForMetadata(
          stem,
          directoryTitle: '.标准',
          fileNames: ['$stem .zip'],
        );
        expect(gateway.searchKeywords.first, title, reason: stem);
        expect(gateway.searchKeywords.length, lessThanOrEqualTo(3));
        expect(matched?.id, book.id, reason: stem);
      }
    },
  );

  test('circle and joint credits identify creators in bracket tags', () async {
    connectSettings();
    const title = 'ちゅこちゅこ むちゅー';
    const author = '雪雨こん';
    final book = subject(title: title, authors: [author]);
    gateway.subjects[book.id] = book;
    gateway.searchResultsByKeyword[title] = [book];
    for (final stem in [
      '[雪雨亭 ($author)] $title',
      '(C104) [雪雨亭 ($author)] $title (オリジナル)',
      '(归档) [雪雨亭 (別の作家, $author)] $title',
      '$title【雪雨亭 (別の作家 × $author)】',
      for (final separator in ['/', '／', '&', '＆', '・', '、', '；'])
        '$title [別の作家$separator$author]',
    ]) {
      gateway.searchKeywords.clear();
      final matched = await service.matchSubjectForMetadata(stem);
      expect(matched?.id, book.id, reason: stem);
      expect(gateway.searchKeywords.first, title, reason: stem);
    }

    const penName = '雪雨・こん';
    final alternate = subject(title: title, authors: [penName]);
    gateway.subjects[book.id] = alternate;
    gateway.searchResultsByKeyword[title] = [alternate];
    expect(
      (await service.matchSubjectForMetadata(
        '$title [雪雨亭 (別の作家, $penName)]',
      ))?.id,
      alternate.id,
    );
  });

  test(
    'metadata searches the main title of a book with bonus material',
    () async {
      connectSettings();
      final book = subject(title: '星际漫游', authors: ['作者甲']);
      gateway.subjects[book.id] = book;
      gateway.searchResultsByKeyword[book.title] = [book];

      for (final bonus in [
        '4Pリーフレット',
        '書店限定小冊子 + 別冊特典',
        'イラストカード',
        '応援店ペーパー',
        '描き下ろし4P',
      ]) {
        gateway.searchKeywords.clear();
        final stem = '[作者甲] 星际漫游 + $bonus [中国翻訳]';
        final matched = await service.matchSubjectForMetadata(
          stem,
          directoryTitle: stem,
          fileNames: ['$stem .zip'],
        );
        expect(gateway.searchKeywords.first, book.title);
        expect(matched?.id, book.id);
      }
    },
  );

  test('unlabeled extras need a clear bonus or author evidence', () async {
    connectSettings();
    final book = subject(title: '星际漫游', authors: ['作者甲']);
    gateway.subjects[book.id] = book;
    gateway.searchResultsByKeyword[book.title] = [book];

    final known = await service.matchSubjectForMetadata(
      '星际漫游 + 別冊特典 + 書店限定小冊子',
    );
    expect(known?.id, book.id);
    for (final title in ['星际漫游 ＋ メモ', '星际漫游 + 別冊特典 + メモ']) {
      expect(await service.matchSubjectForMetadata(title), isNull);
    }
    final withAuthor = await service.matchSubjectForMetadata(
      '星际漫游 ＋ メモ',
      authors: ['作者甲'],
    );
    expect(withAuthor?.id, book.id);

    final full = subject(id: 43, title: '星际漫游 + メモ', authors: ['作者甲']);
    gateway.subjects[full.id] = full;
    gateway.searchResultsByKeyword[full.title] = [full];
    expect(
      (await service.matchSubjectForMetadata(full.title, authors: ['作者甲']))?.id,
      full.id,
    );
  });

  test(
    'metadata checks both names of a bilingual book on the same entry',
    () async {
      connectSettings();
      const original = 'ほしの航路';
      final book = subject(
        title: '星际航路',
        nameCn: '星际航路',
        originalTitle: original,
        authors: ['作者甲'],
      );
      final other = subject(
        id: 43,
        title: '另一个译名',
        nameCn: '另一个译名',
        originalTitle: original,
        authors: ['作者甲'],
      );
      gateway.subjects.addAll({book.id: book, other.id: other});
      gateway.searchResultsByKeyword.addAll({
        original: [other, book],
        book.nameCn: [book],
      });

      final matched = await service.matchSubjectForMetadata(
        '[作者甲] ほしの航路 星際航路[译本标记]',
      );
      expect(gateway.searchKeywords.take(2), [original, book.nameCn]);
      expect(matched?.id, book.id);
    },
  );

  test(
    'bilingual matches can use both exact names without author tags',
    () async {
      connectSettings();
      for (final (stem, original, translation) in [
        (
          '[虎助遥人] ガールズふぇてぃくしょん 求愛少女性癖全紀錄 [中国翻訳] [DL版]',
          'ガールズふぇてぃくしょん',
          '求愛少女性癖全紀錄',
        ),
        (
          'ガールズふぇてぃくしょん ★Love 4 求愛♡ ~記錄♪ [中文通譯]',
          'ガールズふぇてぃくしょん',
          '★Love 4 求愛♡ ~記錄♪',
        ),
        ('魔法少女の 夜／星夜♥ 2 [中國語]', '魔法少女の 夜', '星夜♥ 2'),
        ('星が降る|記憶☆ + イラストカード', '星が降る', '記憶☆'),
      ]) {
        final translatedKeyword = OpenCC.traditionalToSimplified(translation);
        final book = subject(
          title: translatedKeyword,
          nameCn: translatedKeyword,
          originalTitle: original,
          authors: ['虎助遥人'],
        );
        final otherTranslation = subject(
          id: 43,
          title: '另一个译名',
          nameCn: '另一个译名',
          originalTitle: original,
          authors: book.authors,
        );
        final otherOriginal = subject(
          id: 44,
          title: translatedKeyword,
          nameCn: translatedKeyword,
          originalTitle: '別の作品',
          authors: book.authors,
        );
        for (final candidate in [book, otherTranslation, otherOriginal]) {
          gateway.subjects[candidate.id] = candidate;
        }
        gateway.searchResultsByKeyword
          ..clear()
          ..[original] = [otherTranslation, book]
          ..[translatedKeyword] = [otherOriginal, book];
        gateway.searchKeywords.clear();
        final matched = await service.matchSubjectForMetadata(stem);
        expect(matched?.id, book.id, reason: stem);
        expect(gateway.searchKeywords.take(2), [original, translatedKeyword]);
        expect(gateway.searchKeywords.length, lessThanOrEqualTo(3));

        gateway.searchResultsByKeyword[original] = [otherTranslation];
        gateway.searchResultsByKeyword[translatedKeyword] = [otherOriginal];
        expect(
          await service.matchSubjectForMetadata(stem),
          isNull,
          reason: stem,
        );
      }
    },
  );

  test('an unlabeled author word remains part of the title', () async {
    connectSettings();
    gateway.searchResults = [
      const BangumiSubject(
        id: 42,
        title: 'The Author Story',
        originalTitle: '',
        coverUrl: '',
        totalEpisodes: 1,
        totalVolumes: 1,
      ),
    ];
    gateway.subjects[42] = gateway.searchResults.single;

    final result = await service.matchSubjectForMetadata('The Author Story');

    expect(result?.id, 42);
    expect(gateway.searchKeywords, ['The Author Story']);
  });

  test(
    'metadata matching uses an author hint to resolve duplicate titles',
    () async {
      connectSettings();
      gateway.searchResults = [
        subject(),
        const BangumiSubject(
          id: 43,
          title: 'Title',
          originalTitle: 'Other original',
          coverUrl: 'other',
          totalEpisodes: 12,
          totalVolumes: 2,
        ),
      ];
      gateway.subjects[42] = const BangumiSubject(
        id: 42,
        title: 'Title',
        originalTitle: 'Original',
        coverUrl: 'cover',
        totalEpisodes: 24,
        totalVolumes: 4,
        authors: ['First author'],
      );
      gateway.subjects[43] = const BangumiSubject(
        id: 43,
        title: 'Title',
        originalTitle: 'Other original',
        coverUrl: 'other',
        totalEpisodes: 12,
        totalVolumes: 2,
        authors: ['Correct author'],
      );

      final result = await service.matchSubjectForMetadata(
        'Title 作者：【Correct author】',
      );

      expect(result?.id, 43);
      expect(gateway.subjectCalls, [42, 43]);
    },
  );

  test('metadata author matching falls back to credited persons', () async {
    connectSettings();
    gateway.searchResults = [subject()];
    gateway.subjects[42] = subject();
    gateway.persons[42] = const [
      BangumiSubjectPerson(name: 'Credited Author', relation: '原作'),
      BangumiSubjectPerson(name: 'Credited Author', relation: '出版社'),
    ];

    final result = await service.matchSubjectForMetadata(
      'Title 作者：[Credited Author]',
    );

    expect(result?.id, 42);
    expect(gateway.personCalls, [42]);
  });

  test('metadata author matching rejects unrelated person credits', () async {
    connectSettings();
    gateway.searchResults = [subject()];
    gateway.subjects[42] = subject();
    gateway.persons[42] = const [
      BangumiSubjectPerson(name: 'Wrong Credit', relation: '出版社'),
    ];

    final result = await service.matchSubjectForMetadata(
      'Title 作者：[Wrong Credit]',
    );

    expect(result, isNull);
    expect(gateway.personCalls, [42]);
  });

  test('metadata matching rejects a non-exact search result', () async {
    connectSettings();
    gateway.searchResults = [
      const BangumiSubject(
        id: 43,
        title: 'Similar title',
        originalTitle: 'Similar original',
        coverUrl: '',
        totalEpisodes: 0,
        totalVolumes: 0,
      ),
    ];
    gateway.subjects[43] = gateway.searchResults.single;

    final result = await service.matchSubjectForMetadata('Title');

    expect(result, isNull);
  });

  test(
    'page and control filenames do not replace a valid work title',
    () async {
      connectSettings();
      gateway.searchResults = [subject(title: '猫之眼')];
      gateway.subjects[42] = gateway.searchResults.single;
      final matched = await service.matchSubjectForMetadata(
        '猫之眼',
        fileNames: [
          '001_cover.jpg',
          '002_img0001.jpg',
          '628_i_u_photo.jpg',
          'metadata.json',
          '[篆儀通文書坊漢化] 招募.jpg',
          '(C103) credit.png',
          '4Pリーフレット_p01.jpg',
          'メロンブックス限定小冊子_p01.jpg',
          'おまけ_p01.jpg',
        ],
      );
      expect(matched?.id, 42);
      expect(gateway.searchKeywords, ['猫之眼', '貓之眼']);
    },
  );

  test(
    'mixed release markers and author labels are order independent',
    () async {
      connectSettings();
      gateway.searchResults = [subject(title: '猫之眼')];
      gateway.subjects[42] = subject(title: '猫之眼', authors: ['北条司']);
      final matched = await service.matchSubjectForMetadata(
        '(成年コミック) 猫之眼 [中国翻訳] [無修正] [DL版] 作者:[北条司]',
      );
      expect(matched?.id, 42);
      expect(matched?.authors, ['北条司']);
    },
  );

  test(
    'a catalog prefix needs independent filename or author evidence',
    () async {
      connectSettings();
      gateway.searchResults = [subject(title: '女儿的朋友', nameCn: '女儿的朋友')];
      gateway.subjects[42] = gateway.searchResults.single;
      expect(await service.matchSubjectForMetadata('N 女儿的朋友'), isNull);
      final matched = await service.matchSubjectForMetadata(
        'N 女儿的朋友',
        fileNames: ['[女兒的朋友]卷01.kepub.epub'],
      );
      expect(matched?.id, 42);
    },
  );

  test('a shared parent directory cannot identify an unnamed file', () async {
    connectSettings();
    gateway.searchResults = [subject(title: 'Library')];
    gateway.subjects[42] = gateway.searchResults.single;
    expect(
      await service.matchSubjectForMetadata(
        '001',
        directoryTitle: 'Library',
        fileNames: ['001.cbz'],
      ),
      isNull,
    );
  });

  test('a creator prefix must match actual creative credits', () async {
    connectSettings();
    gateway.searchResults = [subject(title: '猫之眼')];
    gateway.subjects[42] = subject(title: '猫之眼', authors: ['北条司']);
    expect(
      (await service.matchSubjectForMetadata(
        '[北条司][猫之眼]',
        fileNames: ['[北条司][猫之眼]卷01_p001_img001.png'],
      ))?.id,
      42,
    );
    gateway.persons[42] = const [
      BangumiSubjectPerson(name: '汉化组', relation: '出版社'),
    ];
    expect(
      await service.matchSubjectForMetadata(
        '猫之眼',
        fileNames: ['[汉化组][猫之眼]卷01_p001_img001.png'],
      ),
      isNull,
    );
  });

  test(
    'conflicting member works cannot be outweighed by duplicate pages',
    () async {
      connectSettings();
      gateway.searchResults = [
        subject(title: '作品甲'),
        subject(id: 43, title: '作品乙'),
      ];
      gateway.subjects[42] = gateway.searchResults.first;
      gateway.subjects[43] = gateway.searchResults.last;
      final matched = await service.matchSubjectForMetadata(
        '待整理',
        fileNames: [
          for (var page = 1; page <= 100; page++)
            '[作品甲]卷01_p${page}_img001.png',
          '[作品乙]卷02_p001_img001.png',
        ],
      );
      expect(matched, isNull);
    },
  );

  test('detail aliases can confirm a regional translated title', () async {
    connectSettings();
    gateway.searchResults = [subject(title: '另一译名')];
    gateway.subjects[42] = subject(title: '另一译名', aliases: ['膽大黨']);
    final matched = await service.matchSubjectForMetadata('胆大党');
    expect(matched?.id, 42);
    expect(matched?.title, '另一译名');
  });

  test('an alias shared by two works remains ambiguous', () async {
    connectSettings();
    gateway.searchResults = [
      subject(title: '作品甲'),
      subject(id: 43, title: '作品乙'),
    ];
    gateway.subjects[42] = subject(title: '作品甲', aliases: ['共同别名']);
    gateway.subjects[43] = subject(id: 43, title: '作品乙', aliases: ['共同别名']);
    expect(await service.matchSubjectForMetadata('共同别名'), isNull);
  });

  test(
    'Japanese long vowels and numeric title content stay significant',
    () async {
      connectSettings();
      gateway.searchResults = [subject(title: 'ガール')];
      gateway.subjects[42] = gateway.searchResults.single;
      expect(await service.matchSubjectForMetadata('ガル'), isNull);
      gateway.searchResults = [subject(title: '20世纪少年')];
      gateway.subjects[42] = gateway.searchResults.single;
      expect((await service.matchSubjectForMetadata('20世纪少年'))?.id, 42);
      expect(await service.matchSubjectForMetadata('21世纪少年'), isNull);
    },
  );

  test(
    'magazine issues match after release cleanup and digit normalization',
    () async {
      connectSettings();
      gateway.searchResults = [
        subject(title: 'COMIC BAVEL 2026年07月号', platform: '杂志'),
      ];
      gateway.subjects[42] = gateway.searchResults.single;
      final matched = await service.matchSubjectForMetadata(
        'COMIC BAVEL ２０２６年７月号 [中国翻訳] [無修正] [DL版]',
      );
      expect(matched?.id, 42);
    },
  );

  test(
    'another magazine issue and the series entry cannot satisfy an issue',
    () async {
      connectSettings();
      gateway.searchResults = [
        subject(title: 'COMIC BAVEL', platform: '杂志'),
        subject(id: 43, title: 'COMIC BAVEL 2026年8月号', platform: '杂志'),
      ];
      gateway.subjects[42] = gateway.searchResults.first;
      gateway.subjects[43] = gateway.searchResults.last;
      expect(
        await service.matchSubjectForMetadata('COMIC BAVEL 2026年7月号'),
        isNull,
      );
    },
  );

  test('detail platform is checked even if the summary omits it', () async {
    connectSettings();
    gateway.searchResults = [subject(title: 'Title')];
    gateway.subjects[42] = subject(title: 'Title', platform: '小说');
    expect(await service.matchSubjectForMetadata('Title'), isNull);
  });

  test(
    'a creator FANBOX collection does not use its external number as an id',
    () async {
      connectSettings();
      gateway.searchResults = [subject(id: 3446917, title: 'pixivFANBOX')];
      expect(
        await service.matchSubjectForMetadata(
          '3446917-[反発属性] pixivFANBOX [Chinese]',
        ),
        isNull,
      );
      expect(gateway.searchKeywords, isEmpty);
      expect(gateway.subjectCalls, isEmpty);
    },
  );

  test('另一格式的同卷全名可印证拼音缩写，冲突与歧义仍不匹配', () async {
    connectSettings();
    const title = '女儿的朋友';
    const files = ['Nedpy 第01卷.pdf', '女兒的朋友 第01卷.kepub.epub'];
    final book = subject(title: title, nameCn: title, authors: ['作者甲']);
    gateway.searchResults = [book];
    gateway.subjects[42] = book;
    expect(
      (await service.matchSubjectForMetadata(title, fileNames: files))?.id,
      42,
    );
    expect(gateway.searchKeywords, isNot(contains('Nedpy')));
    for (final conflicting in [
      [files.first],
      [files.first, '女兒的朋友 第02卷.epub'],
      [files.first, '女兒的朋友 第01卷.pdf'],
      ['Other 第01卷.pdf', files.last],
      [...files, '另一部漫画 第02卷.cbz'],
    ]) {
      expect(
        await service.matchSubjectForMetadata(title, fileNames: conflicting),
        isNull,
        reason: '$conflicting',
      );
    }
    expect(
      await service.matchSubjectForMetadata(
        title,
        fileNames: files,
        authors: ['作者乙'],
      ),
      isNull,
    );
    final other = subject(id: 43, title: title, nameCn: title);
    gateway.searchResults = [book, other];
    gateway.subjects[43] = other;
    expect(
      await service.matchSubjectForMetadata(title, fileNames: files),
      isNull,
    );
  });

  test('a bare serial stem cannot invent or override a work title', () async {
    connectSettings();
    gateway.searchResults = [subject(title: '女儿的朋友', nameCn: '女儿的朋友')];
    gateway.subjects[42] = gateway.searchResults.single;
    expect(
      await service.matchSubjectForMetadata(
        'Nedpy',
        fileNames: ['Nedpy_01.pdf'],
      ),
      isNull,
    );
    expect(
      (await service.matchSubjectForMetadata(
        '女儿的朋友',
        fileNames: ['Nedpy_01.pdf'],
      ))?.id,
      42,
    );
  });

  test(
    'a detail budget never turns unchecked duplicates into a match',
    () async {
      connectSettings();
      gateway.searchResults = [for (var id = 1; id <= 6; id++) subject(id: id)];
      expect(await service.matchSubjectForMetadata('Title'), isNull);
      expect(gateway.subjectCalls.length, lessThanOrEqualTo(5));
    },
  );

  test('searches stay bounded when member names conflict', () async {
    connectSettings();
    final matched = await service.matchSubjectForMetadata(
      '待整理',
      fileNames: ['[作品甲]卷01.epub', '[作品乙]卷02.epub', '[作品丙]卷03.epub'],
    );
    expect(matched, isNull);
    expect(gateway.searchKeywords.length, 3);
  });

  test(
    'metadata id binds once and keeps existing remote progress without metadata writes',
    () async {
      connectSettings();
      gateway.subjects[42] = subject();
      gateway.collection = collection(
        epStatus: 12,
        volStatus: 3,
        rate: 8,
        type: 2,
      );
      var metadataWrites = 0;
      configureBangumiBindingMetadataHandler(({
        required String scopeId,
        required String sourceKey,
        required String comicId,
        required BangumiSubject subject,
      }) async {
        metadataWrites++;
      });

      await Future.wait([
        for (var count = 0; count < 3; count++)
          service.bindFromMetadata(
            scopeId: '',
            sourceKey: 'source',
            comicId: 'comic',
            subjectId: 42,
          ),
      ]);

      final bound = service.bindingFor('source', 'comic')!;
      expect(bound.subjectId, 42);
      expect(bound.progressMode, BangumiProgressMode.auto);
      expect(bound.lastRemoteEpisode, 12);
      expect(bound.lastRemoteVolume, 3);
      expect(bound.rating, 8);
      expect(bound.collectionStatus, BangumiCollectionStatus.completed);
      expect(gateway.subjectCalls, [42]);
      expect(gateway.createFields, isEmpty);
      expect(gateway.patchFields, isEmpty);
      expect(metadataWrites, 0);
      expect(saveCount, 1);
    },
  );

  test(
    'a completed chapter waits for metadata binding and uploads the first progress',
    () async {
      connectSettings();
      gateway.subjects[42] = subject();
      final waiting = Completer<void>();
      gateway.getCollectionBlocker = waiting;
      final binding = service.bindFromMetadata(
        scopeId: '',
        sourceKey: 'source',
        comicId: 'comic',
        subjectId: 42,
      );
      await pumpEventQueue();
      final completed = service.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第2话',
      );
      waiting.complete();
      await Future.wait([binding, completed]);

      expect(gateway.createFields.single.$1, 42);
      expect(gateway.createFields.single.$2, {'type': 1});
      expect(gateway.collection!.type, 3);
      expect(gateway.collection!.epStatus, 2);
      expect(service.bindingFor('source', 'comic')!.lastRemoteEpisode, 2);
    },
  );

  test(
    'metadata binding preserves an explicit subject and parsing mode',
    () async {
      connectSettings();
      final original = binding().copyWith(
        subjectId: 99,
        progressMode: BangumiProgressMode.volume,
      );
      setBinding(original);
      await service.bindFromMetadata(
        scopeId: '',
        sourceKey: 'source',
        comicId: 'comic',
        subjectId: 42,
      );
      expect(service.bindingFor('source', 'comic'), original);
      expect(gateway.operationCalls, isEmpty);
      expect(gateway.subjectCalls, isEmpty);
      expect(saveCount, 0);
    },
  );

  test(
    'metadata binding defers until connected and does not enable automatic upload',
    () async {
      gateway.subjects[42] = subject();
      await service.bindFromMetadata(
        scopeId: '',
        sourceKey: 'source',
        comicId: 'comic',
        subjectId: 42,
      );
      expect(service.bindingFor('source', 'comic'), isNull);
      connectSettings();
      appdata.settings['bangumiAutoSyncEnabled'] = false;
      for (final id in [0, -1]) {
        await service.bindFromMetadata(
          scopeId: '',
          sourceKey: 'source',
          comicId: 'comic',
          subjectId: id,
        );
      }
      expect(gateway.subjectCalls, isEmpty);
      await service.bindFromMetadata(
        scopeId: '',
        sourceKey: 'source',
        comicId: 'comic',
        subjectId: 42,
      );
      await service.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第2话',
      );
      expect(service.bindingFor('source', 'comic')!.subjectId, 42);
      expect(gateway.collection!.epStatus, 0);
      expect(gateway.patchFields, isEmpty);
      expect(appdata.settings['bangumiAutoSyncEnabled'], isFalse);
    },
  );

  for (final changeCredentials in [false, true]) {
    test(
      'metadata binding ignores a stale ${changeCredentials ? 'account' : 'library'} during subject lookup',
      () async {
        connectSettings();
        gateway.subjects[42] = subject();
        final waiting = Completer<void>();
        gateway.subjectBlocker = waiting;
        var scope = 'library-a';
        final scoped = BangumiService.forTesting(
          gatewayFactory: (_) => gateway,
          scopeResolver: (_) => scope,
        );
        final binding = scoped.bindFromMetadata(
          scopeId: scope,
          sourceKey: 'source',
          comicId: 'comic',
          subjectId: 42,
        );
        final rejected = expectLater(binding, throwsA(isA<Exception>()));
        await pumpEventQueue();
        if (changeCredentials) {
          appdata.settings['bangumiUsername'] = 'another-user';
        } else {
          scope = 'library-b';
        }
        waiting.complete();
        await rejected;
        expect(scoped.bindingFor('source', 'comic'), isNull);
        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.createFields, isEmpty);
      },
    );
  }

  test('failed metadata lookup can be retried on the next detection', () async {
    connectSettings();
    gateway.subjectError = const BangumiApiException(503, 'Unavailable');
    await expectLater(
      service.bindFromMetadata(
        scopeId: '',
        sourceKey: 'source',
        comicId: 'comic',
        subjectId: 42,
      ),
      throwsA(isA<BangumiApiException>()),
    );
    expect(service.bindingFor('source', 'comic'), isNull);
    gateway.subjectError = null;
    gateway.subjects[42] = subject();
    await service.bindFromMetadata(
      scopeId: '',
      sourceKey: 'source',
      comicId: 'comic',
      subjectId: 42,
    );
    expect(service.bindingFor('source', 'comic')!.subjectId, 42);
  });

  test('binding does not wait for the metadata writer', () async {
    connectSettings();
    final started = Completer<void>();
    final release = Completer<void>();
    configureBangumiBindingMetadataHandler(({
      required String scopeId,
      required String sourceKey,
      required String comicId,
      required BangumiSubject subject,
    }) async {
      started.complete();
      await release.future;
    });

    final result = await service
        .bind(
          sourceKey: 'webdav_library',
          comicId: 'comic',
          subject: subject(),
          mode: BangumiProgressMode.episode,
        )
        .timeout(const Duration(seconds: 1));

    expect(result.subjectId, 42);
    expect(service.bindingFor('webdav_library', 'comic'), result);
    await started.future;
    expect(release.isCompleted, isFalse);
    release.complete();
    await pumpEventQueue();
  });

  test('background metadata failure does not undo a binding', () async {
    connectSettings();
    configureBangumiBindingMetadataHandler(({
      required String scopeId,
      required String sourceKey,
      required String comicId,
      required BangumiSubject subject,
    }) async {
      throw StateError('WebDAV unavailable');
    });

    final result = await service.bind(
      sourceKey: 'webdav_library',
      comicId: 'comic',
      subject: subject(),
      mode: BangumiProgressMode.episode,
    );
    await pumpEventQueue();

    expect(service.bindingFor('webdav_library', 'comic'), result);
  });

  test('bindings are isolated by the active comic library scope', () async {
    connectSettings();
    gateway.collection = collection();
    var scope = 'library-a';
    final scopedService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      scopeResolver: (_) => scope,
    );

    final first = await scopedService.bind(
      sourceKey: 'webdav_library',
      comicId: 'same/path',
      subject: subject(),
      mode: BangumiProgressMode.episode,
    );
    scope = 'library-b';
    expect(scopedService.bindingFor('webdav_library', 'same/path'), isNull);
    final second = await scopedService.bind(
      sourceKey: 'webdav_library',
      comicId: 'same/path',
      subject: const BangumiSubject(
        id: 43,
        title: 'Other',
        originalTitle: 'Other',
        coverUrl: '',
        totalEpisodes: 1,
        totalVolumes: 1,
      ),
      mode: BangumiProgressMode.episode,
    );

    expect(second.subjectId, 43);
    scope = 'library-a';
    expect(scopedService.bindingFor('webdav_library', 'same/path'), first);
    expect((appdata.settings['bangumiBindings'] as Map), hasLength(2));
  });

  test(
    'initialization migrates a legacy binding into the active scope',
    () async {
      connectSettings();
      final legacy = binding().copyWith(
        sourceKey: 'webdav_library',
        comicId: 'book',
      );
      setBinding(legacy);
      final scopedService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        scopeResolver: (_) => 'library-a',
      );

      await scopedService.initialize();

      final migrated = scopedService.bindingFor('webdav_library', 'book');
      expect(migrated?.scopeId, 'library-a');
      expect((appdata.settings['bangumiBindings'] as Map).keys, [
        bangumiBindingKey('webdav_library', 'book', scopeId: 'library-a'),
      ]);
    },
  );

  test(
    'scoped migration persists pending progress before replacing its binding',
    () async {
      connectSettings();
      final legacy = binding().copyWith(
        sourceKey: 'webdav_library',
        comicId: 'book',
      );
      setBinding(legacy);
      final legacyKey = bangumiBindingKey('webdav_library', 'book');
      final scopedKey = bangumiBindingKey(
        'webdav_library',
        'book',
        scopeId: 'library-a',
      );
      final implicitData = <String, dynamic>{
        'bangumiPendingProgress': {
          legacyKey: {
            'ep_status': {
              'field': 'ep_status',
              'value': 28,
              'attempts': 0,
              'nextAttemptAt': DateTime(2100).millisecondsSinceEpoch,
              'subjectId': 42,
              'username': 'alice',
            },
          },
        },
      };
      final implicitSaveStarted = Completer<void>();
      final allowImplicitSave = Completer<void>();
      var implicitSaveCompleted = false;
      var settingsSaves = 0;
      final scopedService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        scopeResolver: (_) => 'library-a',
        implicitData: implicitData,
        writeImplicitData: () async {
          implicitSaveStarted.complete();
          await allowImplicitSave.future;
          implicitSaveCompleted = true;
        },
        saveSettings: () async {
          expect(implicitSaveCompleted, isTrue);
          settingsSaves++;
        },
        timerFactory: (duration, callback) =>
            RecordingTimer(duration, callback),
      );

      final initialization = scopedService.initialize();
      await implicitSaveStarted.future;

      expect(settingsSaves, 0);
      expect(
        appdata.settings['bangumiBindings'],
        containsPair(legacyKey, isNotNull),
      );
      expect(
        appdata.settings['bangumiBindings'],
        isNot(containsPair(scopedKey, anything)),
      );

      allowImplicitSave.complete();
      await initialization;

      expect(settingsSaves, 1);
      expect(
        appdata.settings['bangumiBindings'],
        containsPair(scopedKey, isNotNull),
      );
      expect(
        implicitData['bangumiPendingProgress'],
        containsPair(scopedKey, isNotNull),
      );
      expect(
        implicitData['bangumiPendingProgress'],
        isNot(containsPair(legacyKey, anything)),
      );
    },
  );

  test(
    'failed pending persistence leaves the legacy binding recoverable',
    () async {
      connectSettings();
      final legacy = binding().copyWith(
        sourceKey: 'webdav_library',
        comicId: 'book',
      );
      setBinding(legacy);
      final legacyKey = bangumiBindingKey('webdav_library', 'book');
      final scopedKey = bangumiBindingKey(
        'webdav_library',
        'book',
        scopeId: 'library-a',
      );
      final implicitData = <String, dynamic>{
        'bangumiPendingProgress': {
          legacyKey: {
            'ep_status': {
              'field': 'ep_status',
              'value': 28,
              'attempts': 0,
              'nextAttemptAt': DateTime(2100).millisecondsSinceEpoch,
              'subjectId': 42,
              'username': 'alice',
            },
          },
        },
      };
      var settingsSaves = 0;
      final scopedService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        scopeResolver: (_) => 'library-a',
        implicitData: implicitData,
        writeImplicitData: () async => throw StateError('implicit save failed'),
        saveSettings: () async => settingsSaves++,
      );

      await expectLater(scopedService.initialize(), throwsStateError);

      expect(settingsSaves, 0);
      expect(
        appdata.settings['bangumiBindings'],
        containsPair(legacyKey, isNotNull),
      );
      expect(
        appdata.settings['bangumiBindings'],
        isNot(containsPair(scopedKey, anything)),
      );
      expect(
        implicitData['bangumiPendingProgress'],
        containsPair(legacyKey, isNotNull),
      );
      expect(
        implicitData['bangumiPendingProgress'],
        isNot(containsPair(scopedKey, anything)),
      );
    },
  );

  test('connect rejects an empty username without changing settings', () async {
    appdata.settings['bangumiAccessToken'] = 'old-token';
    appdata.settings['bangumiUsername'] = 'old-user';

    for (final username in ['', '   ']) {
      gateway.user = BangumiUser(username, 'Alice');

      await expectLater(service.connect('new-token'), throwsStateError);

      expect(appdata.settings['bangumiAccessToken'], 'old-token');
      expect(appdata.settings['bangumiUsername'], 'old-user');
      expect(saveCount, 0);
    }
  });

  test('bind patches only higher reliable episode progress', () async {
    connectSettings();
    gateway.collection = collection(epStatus: 10, rate: 7);

    final result = await service.bind(
      sourceKey: 'source',
      comicId: 'comic',
      subject: subject(),
      mode: BangumiProgressMode.episode,
      reliableLocalProgress: const BangumiProgress(
        BangumiProgressField.episode,
        12,
      ),
    );

    expect(gateway.patchFields, [
      {'ep_status': 12},
    ]);
    expect(result.lastRemoteEpisode, 12);
    expect(result.lastRemoteVolume, 3);
    expect(result.rating, 7);
    expect(result.collectionStatus, BangumiCollectionStatus.reading);
    expect(service.bindingFor('source', 'comic'), result);
  });

  test('bind rejects an invalid subject before making a remote call', () async {
    connectSettings();
    const invalidSubject = BangumiSubject(
      id: 0,
      title: 'Title',
      originalTitle: 'Original',
      coverUrl: 'cover',
      totalEpisodes: 24,
      totalVolumes: 4,
    );

    await expectLater(
      service.bind(
        sourceKey: 'source',
        comicId: 'comic',
        subject: invalidSubject,
        mode: BangumiProgressMode.episode,
      ),
      throwsArgumentError,
    );

    expect(gateway.collectionCalls, isEmpty);
    expect(gateway.createFields, isEmpty);
    expect(gateway.patchFields, isEmpty);
    expect(saveCount, 0);
  });

  test(
    'bind rejects negative subject totals before making a remote call',
    () async {
      connectSettings();
      const invalidSubject = BangumiSubject(
        id: 42,
        title: 'Title',
        originalTitle: 'Original',
        coverUrl: 'cover',
        totalEpisodes: -1,
        totalVolumes: 4,
      );

      await expectLater(
        service.bind(
          sourceKey: 'source',
          comicId: 'comic',
          subject: invalidSubject,
          mode: BangumiProgressMode.episode,
        ),
        throwsArgumentError,
      );

      expect(gateway.collectionCalls, isEmpty);
      expect(gateway.createFields, isEmpty);
      expect(gateway.patchFields, isEmpty);
      expect(saveCount, 0);
    },
  );

  test('bind rejects an invalid remote collection without saving', () async {
    connectSettings();
    gateway.collection = collection(epStatus: -1);

    await expectLater(
      service.bind(
        sourceKey: 'source',
        comicId: 'comic',
        subject: subject(),
        mode: BangumiProgressMode.episode,
      ),
      throwsStateError,
    );

    expect(service.bindingFor('source', 'comic'), isNull);
    expect(gateway.patchFields, isEmpty);
    expect(saveCount, 0);
  });

  test('bind retains a higher remote episode progress', () async {
    connectSettings();
    gateway.collection = collection(epStatus: 20);

    final result = await service.bind(
      sourceKey: 'source',
      comicId: 'comic',
      subject: subject(),
      mode: BangumiProgressMode.episode,
      reliableLocalProgress: const BangumiProgress(
        BangumiProgressField.episode,
        12,
      ),
    );

    expect(gateway.patchFields, isEmpty);
    expect(result.lastRemoteEpisode, 20);
  });

  test('bind ignores mismatched and non-positive local progress', () async {
    connectSettings();
    gateway.collection = collection(epStatus: 10, volStatus: 3);

    final mismatched = await service.bind(
      sourceKey: 'source',
      comicId: 'mismatched',
      subject: subject(),
      mode: BangumiProgressMode.volume,
      reliableLocalProgress: const BangumiProgress(
        BangumiProgressField.episode,
        20,
      ),
    );
    final nonPositive = await service.bind(
      sourceKey: 'source',
      comicId: 'non-positive',
      subject: subject(),
      mode: BangumiProgressMode.episode,
      reliableLocalProgress: const BangumiProgress(
        BangumiProgressField.episode,
        0,
      ),
    );

    expect(gateway.patchFields, isEmpty);
    expect(mismatched.lastRemoteVolume, 3);
    expect(nonPositive.lastRemoteEpisode, 10);
  });

  test(
    'bind creates a collection with reliable progress when absent',
    () async {
      connectSettings();

      final result = await service.bind(
        sourceKey: 'source',
        comicId: 'comic',
        subject: subject(),
        mode: BangumiProgressMode.episode,
        reliableLocalProgress: const BangumiProgress(
          BangumiProgressField.episode,
          12,
        ),
      );

      expect(gateway.createFields, hasLength(1));
      expect(gateway.createFields.single.$1, 42);
      expect(gateway.createFields.single.$2, <String, dynamic>{
        'type': 3,
        'ep_status': 12,
      });
      expect(result.lastRemoteEpisode, 12);
    },
  );

  test('bind creates a default collection without reliable progress', () async {
    connectSettings();

    await service.bind(
      sourceKey: 'source',
      comicId: 'comic',
      subject: subject(),
      mode: BangumiProgressMode.episode,
    );

    expect(gateway.createFields, hasLength(1));
    expect(gateway.createFields.single.$1, 42);
    expect(gateway.createFields.single.$2, <String, dynamic>{'type': 1});
  });

  test(
    'bind reports remote success when persisting a creation fails',
    () async {
      connectSettings();
      final savingService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        saveSettings: () async => throw StateError('save failed'),
      );

      await expectLater(
        savingService.bind(
          sourceKey: 'source',
          comicId: 'comic',
          subject: subject(),
          mode: BangumiProgressMode.episode,
        ),
        throwsA(
          isA<BangumiLocalPersistenceException>().having(
            (error) => error.remoteSucceeded,
            'remoteSucceeded',
            isTrue,
          ),
        ),
      );

      expect(gateway.createFields, hasLength(1));
      expect(savingService.bindingFor('source', 'comic'), isNotNull);
    },
  );

  test('bind does not persist when the remote operation fails', () async {
    connectSettings();
    gateway.collection = collection(epStatus: 10);
    gateway.patchError = StateError('remote failed');

    await expectLater(
      service.bind(
        sourceKey: 'source',
        comicId: 'comic',
        subject: subject(),
        mode: BangumiProgressMode.episode,
        reliableLocalProgress: const BangumiProgress(
          BangumiProgressField.episode,
          12,
        ),
      ),
      throwsStateError,
    );

    expect(service.bindingFor('source', 'comic'), isNull);
  });

  test('refresh updates all remote fields in its local binding', () async {
    connectSettings();
    setBinding(binding(lastRemoteEpisode: 1, lastRemoteVolume: 1, rating: 1));
    gateway.collection = collection(
      epStatus: 12,
      volStatus: 4,
      rate: 9,
      type: 4,
    );

    final result = await service.refresh('source', 'comic');

    expect(result, isNotNull);
    expect(result!.epStatus, 12);
    expect(result.volStatus, 4);
    expect(result.rate, 9);
    expect(result.status, BangumiCollectionStatus.onHold);
    final updated = service.bindingFor('source', 'comic')!;
    expect(updated.lastRemoteEpisode, 12);
    expect(updated.lastRemoteVolume, 4);
    expect(updated.rating, 9);
    expect(updated.collectionStatus, BangumiCollectionStatus.onHold);
    expect(saveCount, 1);
  });

  test(
    'refresh restores the binding when saving its remote state fails',
    () async {
      connectSettings();
      final original = binding(
        lastRemoteEpisode: 1,
        lastRemoteVolume: 1,
        rating: 1,
      );
      setBinding(original);
      gateway.collection = collection(epStatus: 12, volStatus: 4, rate: 9);
      final savingService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        saveSettings: () async => throw StateError('save failed'),
      );

      await expectLater(
        savingService.refresh('source', 'comic'),
        throwsStateError,
      );

      expect(savingService.bindingFor('source', 'comic'), original);
    },
  );

  test(
    'refresh rejects an invalid remote collection without overwriting',
    () async {
      connectSettings();
      final original = binding();
      setBinding(original);
      gateway.collection = collection(rate: 11);

      await expectLater(service.refresh('source', 'comic'), throwsStateError);

      expect(service.bindingFor('source', 'comic'), original);
      expect(saveCount, 0);
    },
  );

  test('refresh rejects an invalid remote collection status', () async {
    connectSettings();
    final original = binding();
    setBinding(original);
    gateway.collection = collection(type: 0);

    await expectLater(service.refresh('source', 'comic'), throwsStateError);

    expect(service.bindingFor('source', 'comic'), original);
    expect(saveCount, 0);
  });

  test(
    'manual progress decrease requires confirmation before patching',
    () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 12, rate: 6);

      await expectLater(
        service.updateManual(
          sourceKey: 'source',
          comicId: 'comic',
          field: BangumiProgressField.episode,
          progress: 10,
          rating: 8,
          allowDecrease: false,
        ),
        throwsA(
          isA<BangumiProgressDecreaseRequired>()
              .having((error) => error.remote, 'remote', 12)
              .having((error) => error.proposed, 'proposed', 10),
        ),
      );

      expect(gateway.patchFields, isEmpty);
    },
  );

  test('manual confirmed decrease patches progress and rating', () async {
    connectSettings();
    setBinding(binding());
    gateway.collection = collection(epStatus: 12, volStatus: 5, rate: 6);

    await service.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: BangumiProgressField.episode,
      progress: 10,
      rating: 8,
      collectionStatus: BangumiCollectionStatus.dropped,
      allowDecrease: true,
    );

    expect(gateway.patchFields, [
      {'ep_status': 10, 'rate': 8, 'type': 5},
    ]);
    final updated = service.bindingFor('source', 'comic')!;
    expect(updated.lastRemoteEpisode, 10);
    expect(updated.lastRemoteVolume, 5);
    expect(updated.rating, 8);
    expect(updated.collectionStatus, BangumiCollectionStatus.dropped);
  });

  test('manual reports remote success when persisting a patch fails', () async {
    connectSettings();
    setBinding(binding(lastRemoteEpisode: 1, lastRemoteVolume: 1, rating: 1));
    gateway.collection = collection(epStatus: 12, volStatus: 5, rate: 6);
    final savingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => throw StateError('save failed'),
    );

    await expectLater(
      savingService.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: BangumiProgressField.episode,
        progress: 13,
        rating: 8,
        allowDecrease: false,
      ),
      throwsA(
        isA<BangumiLocalPersistenceException>().having(
          (error) => error.remoteSucceeded,
          'remoteSucceeded',
          isTrue,
        ),
      ),
    );

    expect(gateway.patchFields, [
      {'ep_status': 13, 'rate': 8},
    ]);
    final updated = savingService.bindingFor('source', 'comic')!;
    expect(updated.lastRemoteEpisode, 13);
    expect(updated.lastRemoteVolume, 5);
    expect(updated.rating, 8);
  });

  test(
    'manual rejects an invalid remote collection without patching',
    () async {
      connectSettings();
      final original = binding();
      setBinding(original);
      gateway.collection = collection(volStatus: -1);

      await expectLater(
        service.updateManual(
          sourceKey: 'source',
          comicId: 'comic',
          field: BangumiProgressField.episode,
          progress: 13,
          rating: 8,
          allowDecrease: false,
        ),
        throwsStateError,
      );

      expect(gateway.patchFields, isEmpty);
      expect(service.bindingFor('source', 'comic'), original);
      expect(saveCount, 0);
    },
  );

  test('manual rating-only updates only its changed field', () async {
    connectSettings();
    setBinding(binding());
    gateway.collection = collection(epStatus: 12, rate: 6);

    await service.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: BangumiProgressField.episode,
      progress: 12,
      rating: 8,
      allowDecrease: false,
    );

    expect(gateway.patchFields, [
      {'rate': 8},
    ]);
  });

  test('manual status-only update patches and caches the status', () async {
    connectSettings();
    setBinding(binding(collectionStatus: BangumiCollectionStatus.reading));
    gateway.collection = collection(
      epStatus: 12,
      volStatus: 5,
      rate: 6,
      type: 3,
    );

    await service.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: null,
      progress: null,
      rating: null,
      collectionStatus: BangumiCollectionStatus.onHold,
      allowDecrease: false,
    );

    expect(gateway.patchFields, [
      {'type': 4},
    ]);
    final updated = service.bindingFor('source', 'comic')!;
    expect(updated.collectionStatus, BangumiCollectionStatus.onHold);
    expect(updated.lastRemoteEpisode, 12);
    expect(updated.lastRemoteVolume, 5);
    expect(updated.rating, 6);
  });

  test(
    'completed status fills both progress dimensions from fresh totals',
    () async {
      connectSettings();
      setBinding(binding(lastRemoteEpisode: 1, lastRemoteVolume: 1));
      gateway.collection = collection(epStatus: 26, volStatus: 2, rate: 6);
      gateway.subjects[42] = subject();
      final key = bangumiBindingKey('source', 'comic');
      final implicitData = <String, dynamic>{
        'bangumiPendingProgress': {
          key: {
            'ep_status': {'value': 28},
            'vol_status': {'value': 3},
          },
        },
      };
      final completingService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        implicitData: implicitData,
      );

      await completingService.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: BangumiProgressField.episode,
        progress: 30,
        rating: null,
        collectionStatus: BangumiCollectionStatus.completed,
        allowDecrease: false,
      );

      expect(gateway.patchFields.single, {
        'type': 2,
        'ep_status': 30,
        'vol_status': 4,
      });
      final updated = completingService.bindingFor('source', 'comic')!;
      expect(updated.lastRemoteEpisode, 30);
      expect(updated.lastRemoteVolume, 4);
      expect(updated.totalEpisodes, 24);
      expect(updated.totalVolumes, 4);
      expect(updated.collectionStatus, BangumiCollectionStatus.completed);
      expect(implicitData['bangumiPendingProgress'], isEmpty);
    },
  );

  test('completed status never lowers progress above subject totals', () async {
    connectSettings();
    setBinding(binding());
    gateway.collection = collection(epStatus: 31, volStatus: 6, type: 3);
    gateway.subjects[42] = subject();

    await service.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: null,
      progress: null,
      rating: null,
      collectionStatus: BangumiCollectionStatus.completed,
      allowDecrease: false,
    );

    expect(gateway.patchFields.single, {'type': 2});
    final updated = service.bindingFor('source', 'comic')!;
    expect(updated.lastRemoteEpisode, 31);
    expect(updated.lastRemoteVolume, 6);
  });

  test(
    'completed status uploads higher compatible episode and volume pending progress',
    () async {
      connectSettings();
      setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
      gateway.collection = collection(epStatus: 20, volStatus: 3);
      gateway.subjects[42] = subject();
      final key = bangumiBindingKey('source', 'comic');
      final implicitData = <String, dynamic>{
        'bangumiPendingProgress': {
          key: {
            'ep_status': {
              'field': 'ep_status',
              'value': 35,
              'attempts': 1,
              'nextAttemptAt': 0,
              'subjectId': 42,
              'username': 'alice',
            },
            'vol_status': {
              'field': 'vol_status',
              'value': 8,
              'attempts': 2,
              'nextAttemptAt': 0,
              'subjectId': 42,
              'username': 'alice',
            },
          },
        },
      };
      final completingService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        implicitData: implicitData,
      );

      await completingService.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: null,
        progress: null,
        rating: null,
        collectionStatus: BangumiCollectionStatus.completed,
        allowDecrease: false,
      );

      expect(gateway.patchFields.single, {
        'type': 2,
        'ep_status': 35,
        'vol_status': 8,
      });
      final updated = completingService.bindingFor('source', 'comic')!;
      expect(updated.lastRemoteEpisode, 35);
      expect(updated.lastRemoteVolume, 8);
      expect(implicitData['bangumiPendingProgress'], isEmpty);
    },
  );

  test('failed completed upload preserves both pending dimensions', () async {
    connectSettings();
    setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
    gateway.collection = collection(epStatus: 20, volStatus: 3);
    gateway.subjects[42] = subject();
    gateway.patchError = const BangumiApiException(503, 'offline');
    final key = bangumiBindingKey('source', 'comic');
    final pendingFields = <String, dynamic>{
      'ep_status': {
        'field': 'ep_status',
        'value': 35,
        'attempts': 1,
        'nextAttemptAt': 0,
        'subjectId': 42,
        'username': 'alice',
      },
      'vol_status': {
        'field': 'vol_status',
        'value': 8,
        'attempts': 2,
        'nextAttemptAt': 0,
        'subjectId': 42,
        'username': 'alice',
      },
    };
    final implicitData = <String, dynamic>{
      'bangumiPendingProgress': {key: pendingFields},
    };
    final completingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      implicitData: implicitData,
    );

    await expectLater(
      completingService.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: null,
        progress: null,
        rating: null,
        collectionStatus: BangumiCollectionStatus.completed,
        allowDecrease: false,
      ),
      throwsA(isA<BangumiApiException>()),
    );

    expect((implicitData['bangumiPendingProgress'] as Map)[key], pendingFields);
  });

  test('manual status compares against fresh remote state', () async {
    connectSettings();
    setBinding(binding(collectionStatus: BangumiCollectionStatus.wish));
    gateway.collection = collection(type: 5);

    await service.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: null,
      progress: null,
      rating: null,
      collectionStatus: BangumiCollectionStatus.dropped,
      allowDecrease: false,
    );

    expect(gateway.patchFields, isEmpty);
    expect(
      service.bindingFor('source', 'comic')!.collectionStatus,
      BangumiCollectionStatus.dropped,
    );
  });

  test('manual rating-only update keeps pending automatic progress', () async {
    connectSettings();
    setBinding(binding(lastRemoteEpisode: 5));
    final implicitData = <String, dynamic>{};
    final automatic = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      implicitData: implicitData,
    );
    gateway.collection = collection(epStatus: 5, rate: 6);
    gateway.patchError = const BangumiApiException(503, 'offline');
    await automatic.onChapterCompleted(
      sourceKey: 'source',
      comicId: 'comic',
      chapterTitle: '第 10 话',
    );
    gateway.patchError = null;
    gateway.patchFields.clear();

    await automatic.updateManual(
      sourceKey: 'source',
      comicId: 'comic',
      field: null,
      progress: null,
      rating: 8,
      allowDecrease: false,
    );

    expect(gateway.patchFields, [
      {'rate': 8},
    ]);
    expect(automatic.hasPendingProgress('source', 'comic'), isTrue);
  });

  test(
    'manual update omits unchanged fields and validates input ranges',
    () async {
      connectSettings();
      setBinding(binding(lastRemoteEpisode: 1, lastRemoteVolume: 2, rating: 3));
      gateway.collection = collection(epStatus: 12, volStatus: 5, rate: 8);

      await service.updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: BangumiProgressField.episode,
        progress: 12,
        rating: 8,
        allowDecrease: false,
      );
      await expectLater(
        service.updateManual(
          sourceKey: 'source',
          comicId: 'comic',
          field: BangumiProgressField.episode,
          progress: -1,
          rating: 8,
          allowDecrease: false,
        ),
        throwsArgumentError,
      );
      await expectLater(
        service.updateManual(
          sourceKey: 'source',
          comicId: 'comic',
          field: BangumiProgressField.episode,
          progress: 12,
          rating: 11,
          allowDecrease: false,
        ),
        throwsArgumentError,
      );

      expect(gateway.patchFields, isEmpty);
      final updated = service.bindingFor('source', 'comic')!;
      expect(updated.lastRemoteEpisode, 12);
      expect(updated.lastRemoteVolume, 5);
      expect(updated.rating, 8);
      expect(saveCount, 1);
    },
  );

  test(
    'updateMode replaces the outer bindings map and unbind stays local',
    () async {
      setBinding(binding());
      final previousBindings = appdata.settings['bangumiBindings'];

      await service.updateMode('source', 'comic', BangumiProgressMode.volume);

      expect(
        appdata.settings['bangumiBindings'],
        isNot(same(previousBindings)),
      );
      expect(
        service.bindingFor('source', 'comic')!.progressMode,
        BangumiProgressMode.volume,
      );
      await service.unbind('source', 'comic');
      expect(service.bindingFor('source', 'comic'), isNull);
      expect(gateway.createFields, isEmpty);
      expect(gateway.patchFields, isEmpty);
    },
  );

  test('updateMode rejects an unbound comic', () async {
    await expectLater(
      service.updateMode('source', 'comic', BangumiProgressMode.volume),
      throwsStateError,
    );
  });

  test('updateMode restores the original binding when saving fails', () async {
    final original = binding();
    setBinding(original);
    final savingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => throw StateError('save failed'),
    );

    await expectLater(
      savingService.updateMode('source', 'comic', BangumiProgressMode.volume),
      throwsStateError,
    );

    expect(savingService.bindingFor('source', 'comic'), original);
  });

  test('unbind waits for a pending refresh of the same binding', () async {
    connectSettings();
    setBinding(binding());
    gateway.collection = collection(epStatus: 13, volStatus: 5, rate: 8);
    gateway.getCollectionBlocker = Completer<void>();

    final refresh = service.refresh('source', 'comic');
    await pumpEventQueue();
    expect(gateway.collectionCalls, hasLength(1));
    var unbindCompleted = false;
    final unbind = service
        .unbind('source', 'comic')
        .then((_) => unbindCompleted = true);
    await Future<void>.delayed(Duration.zero);
    expect(unbindCompleted, isFalse);

    gateway.getCollectionBlocker!.complete();
    await refresh;
    await unbind;

    expect(service.bindingFor('source', 'comic'), isNull);
  });

  test(
    'updateMode waits for refresh before changing the same binding',
    () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 13, volStatus: 5, rate: 8);
      gateway.getCollectionBlocker = Completer<void>();

      final refresh = service.refresh('source', 'comic');
      await pumpEventQueue();
      expect(gateway.collectionCalls, hasLength(1));
      var updateCompleted = false;
      final update = service
          .updateMode('source', 'comic', BangumiProgressMode.volume)
          .then((_) => updateCompleted = true);
      await Future<void>.delayed(Duration.zero);
      expect(updateCompleted, isFalse);

      gateway.getCollectionBlocker!.complete();
      await refresh;
      await update;

      expect(
        service.bindingFor('source', 'comic')!.progressMode,
        BangumiProgressMode.volume,
      );
    },
  );

  test(
    'a failed binding save does not overwrite a later binding update',
    () async {
      final bindingA = binding();
      final bindingB = bindingForComic('comic-b');
      setBindings([bindingA, bindingB]);
      final firstSaveEntered = Completer<void>();
      final allowFirstSaveToFail = Completer<void>();
      final secondSaveEntered = Completer<void>();
      var saveCalls = 0;
      final savingService = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        saveSettings: () async {
          saveCalls++;
          if (saveCalls == 1) {
            firstSaveEntered.complete();
            await allowFirstSaveToFail.future;
            throw StateError('first save failed');
          }
          secondSaveEntered.complete();
        },
      );

      final updateA = savingService.updateMode(
        'source',
        'comic',
        BangumiProgressMode.volume,
      );
      await firstSaveEntered.future;
      final updateB = savingService.updateMode(
        'source',
        'comic-b',
        BangumiProgressMode.volume,
      );
      await Future<void>.delayed(Duration.zero);
      final secondSaveStartedEarly = secondSaveEntered.isCompleted;

      allowFirstSaveToFail.complete();
      await expectLater(updateA, throwsStateError);
      await updateB;

      expect(secondSaveStartedEarly, isFalse);
      expect(savingService.bindingFor('source', 'comic'), bindingA);
      expect(
        savingService.bindingFor('source', 'comic-b')!.progressMode,
        BangumiProgressMode.volume,
      );
    },
  );

  test('a failed unbind does not discard a later binding update', () async {
    final bindingA = binding();
    final bindingB = bindingForComic('comic-b');
    setBindings([bindingA, bindingB]);
    final firstSaveEntered = Completer<void>();
    final allowFirstSaveToFail = Completer<void>();
    final secondSaveEntered = Completer<void>();
    var saveCalls = 0;
    final savingService = BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async {
        saveCalls++;
        if (saveCalls == 1) {
          firstSaveEntered.complete();
          await allowFirstSaveToFail.future;
          throw StateError('first save failed');
        }
        secondSaveEntered.complete();
      },
    );

    final unbindA = savingService.unbind('source', 'comic');
    await firstSaveEntered.future;
    final updateB = savingService.updateMode(
      'source',
      'comic-b',
      BangumiProgressMode.volume,
    );
    await Future<void>.delayed(Duration.zero);
    final secondSaveStartedEarly = secondSaveEntered.isCompleted;

    allowFirstSaveToFail.complete();
    await expectLater(unbindA, throwsStateError);
    await updateB;

    expect(secondSaveStartedEarly, isFalse);
    expect(savingService.bindingFor('source', 'comic'), bindingA);
    expect(
      savingService.bindingFor('source', 'comic-b')!.progressMode,
      BangumiProgressMode.volume,
    );
  });

  test('a corrupted binding returns null instead of throwing', () {
    appdata.settings['bangumiBindings'] = {
      bangumiBindingKey('source', 'comic'): 'not a binding',
    };

    expect(() => service.bindingFor('source', 'comic'), returnsNormally);
    expect(service.bindingFor('source', 'comic'), isNull);
  });

  test('an incomplete or mismatched binding returns null', () {
    final key = bangumiBindingKey('source', 'comic');
    appdata.settings['bangumiBindings'] = {key: {}};
    expect(service.bindingFor('source', 'comic'), isNull);

    appdata.settings['bangumiBindings'] = {
      key: {...binding().toJson(), 'sourceKey': 'another-source'},
    };
    expect(service.bindingFor('source', 'comic'), isNull);

    appdata.settings['bangumiBindings'] = {
      key: {...binding().toJson(), 'subjectId': 0},
    };
    expect(service.bindingFor('source', 'comic'), isNull);
  });

  test('a binding with invalid progress, totals, or rating returns null', () {
    final key = bangumiBindingKey('source', 'comic');
    for (final invalidFields in [
      {'totalEpisodes': -1},
      {'lastRemoteEpisode': -1},
      {'rating': 11},
    ]) {
      appdata.settings['bangumiBindings'] = {
        key: {...binding().toJson(), ...invalidFields},
      };

      expect(service.bindingFor('source', 'comic'), isNull);
    }
  });

  group('shared subject state', () {
    late BangumiBinding first;
    late BangumiBinding second;
    late Map<String, dynamic> implicitData;
    var failSave = false;

    String keyFor(BangumiBinding value) => bangumiBindingKey(
      value.sourceKey,
      value.comicId,
      scopeId: value.scopeId,
    );

    Map<String, dynamic> pending(
      String field,
      int value, {
      String username = 'alice',
      int subjectId = 42,
    }) => {
      'field': field,
      'value': value,
      'attempts': 0,
      'nextAttemptAt': DateTime(2100).millisecondsSinceEpoch,
      'subjectId': subjectId,
      'username': username,
    };

    setUp(() {
      connectSettings();
      first = binding().copyWith(progressMode: BangumiProgressMode.auto);
      second = binding().copyWith(
        sourceKey: 'source-two',
        comicId: 'comic-two',
        scopeId: 'library-two',
        progressMode: BangumiProgressMode.volume,
      );
      setBindings([first, second]);
      implicitData = <String, dynamic>{};
      failSave = false;
      service = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        implicitData: implicitData,
        scopeResolver: (source) => source == 'source-two' ? 'library-two' : '',
        saveSettings: () async {
          saveCount++;
          if (failSave) throw StateError('save failed');
        },
        timerFactory: RecordingTimer.new,
      );
      gateway.collection = collection(epStatus: 12, volStatus: 3, rate: 6);
    });

    tearDown(() => service.dispose());

    test('subject lookup validates keys and only returns active scopes', () {
      final oldLibrary = second.copyWith(scopeId: 'old-library');
      final unrelated = first.copyWith(comicId: 'other', subjectId: 43);
      final invalid = first.copyWith(comicId: 'invalid', rating: 11);
      setBindings([first, second, oldLibrary, unrelated, invalid]);
      appdata.settings['bangumiBindings'] = {
        ...appdata.settings['bangumiBindings'] as Map,
        'wrong-key': first.toJson(),
        'malformed': 'not a binding',
      };

      expect(service.bindingsForSubject(42), [first, second]);
      expect(service.bindingsForSubject(43), [unrelated]);
      expect(service.bindingsForSubject(0), isEmpty);
    });

    test('refresh shares remote state without changing source modes', () async {
      final oldLibrary = second.copyWith(scopeId: 'old-library');
      final unrelated = first.copyWith(comicId: 'other', subjectId: 43);
      setBindings([first, second, oldLibrary, unrelated]);
      gateway.collection = collection(
        epStatus: 18,
        volStatus: 5,
        rate: 9,
        type: 4,
      );

      await service.refresh(first.sourceKey, first.comicId);

      final values = service.bindingsForSubject(42);
      expect(values, hasLength(2));
      expect(values.map((value) => value.lastRemoteEpisode), everyElement(18));
      expect(values.map((value) => value.lastRemoteVolume), everyElement(5));
      expect(values.map((value) => value.rating), everyElement(9));
      expect(
        values.map((value) => value.collectionStatus),
        everyElement(BangumiCollectionStatus.onHold),
      );
      expect(values[0].progressMode, BangumiProgressMode.auto);
      expect(values[1].progressMode, BangumiProgressMode.volume);
      expect(values[1].scopeId, second.scopeId);
      final oldRaw =
          (appdata.settings['bangumiBindings'] as Map)[keyFor(oldLibrary)];
      expect(oldRaw['lastRemoteEpisode'], 18);
      expect(service.bindingsForSubject(43), [unrelated]);
      expect(saveCount, 1);
    });

    test(
      'binding shares fresh subject metadata and collection state',
      () async {
        final oldSecond = second.copyWith(
          subjectTitle: 'Old title',
          totalEpisodes: 1,
          totalVolumes: 1,
        );
        setBindings([oldSecond]);
        gateway.collection = collection(epStatus: 8, volStatus: 2, rate: 7);

        await service.bind(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          subject: subject(),
          mode: BangumiProgressMode.episode,
          reliableLocalProgress: const BangumiProgress(
            BangumiProgressField.episode,
            15,
          ),
        );

        final updated = service.bindingFor(second.sourceKey, second.comicId)!;
        expect(updated.subjectTitle, 'Title');
        expect(updated.totalEpisodes, 24);
        expect(updated.totalVolumes, 4);
        expect(updated.lastRemoteEpisode, 15);
        expect(updated.lastRemoteVolume, 2);
        expect(updated.rating, 7);
        expect(updated.progressMode, BangumiProgressMode.volume);
        expect(updated.scopeId, second.scopeId);
        expect(saveCount, 1);
      },
    );

    test('failed shared refresh restores all previous bindings', () async {
      gateway.collection = collection(epStatus: 18, rate: 9);
      failSave = true;

      await expectLater(
        service.refresh(first.sourceKey, first.comicId),
        throwsStateError,
      );

      expect(service.bindingsForSubject(42), [first, second]);
    });

    test('mode changes never propagate their old public fields', () async {
      second = second.copyWith(lastRemoteEpisode: 1, rating: 2);
      setBindings([first, second]);
      await service.updateMode(
        second.sourceKey,
        second.comicId,
        BangumiProgressMode.episode,
      );
      expect(service.bindingFor(first.sourceKey, first.comicId), first);

      gateway.collection = collection(epStatus: 19, rate: 8);
      gateway.getCollectionBlocker = Completer<void>();
      final refresh = service.refresh(first.sourceKey, first.comicId);
      await pumpEventQueue();
      await service.updateMode(
        second.sourceKey,
        second.comicId,
        BangumiProgressMode.auto,
      );
      gateway.getCollectionBlocker!.complete();
      await refresh;

      final updated = service.bindingFor(second.sourceKey, second.comicId)!;
      expect(updated.progressMode, BangumiProgressMode.auto);
      expect(updated.lastRemoteEpisode, 19);
      expect(updated.rating, 8);
    });

    test(
      'manual decrease clears only matching account subject and field',
      () async {
        second = second.copyWith(progressMode: BangumiProgressMode.auto);
        final otherAccount = first.copyWith(comicId: 'other-account');
        final otherSubject = first.copyWith(
          comicId: 'other-subject',
          subjectId: 43,
        );
        setBindings([first, second, otherAccount, otherSubject]);
        final foreignPending = pending('ep_status', 99, username: 'bob');
        final unrelatedPending = pending('ep_status', 80, subjectId: 43);
        implicitData['bangumiPendingProgress'] = {
          keyFor(first): {
            'ep_status': pending('ep_status', 20),
            'vol_status': pending('vol_status', 6),
          },
          keyFor(second): {
            'ep_status': pending('ep_status', 30),
            'vol_status': pending('vol_status', 7),
          },
          keyFor(otherAccount): {'ep_status': foreignPending},
          keyFor(otherSubject): {'ep_status': unrelatedPending},
        };

        await service.updateManual(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          field: BangumiProgressField.episode,
          progress: 5,
          rating: 8,
          collectionStatus: BangumiCollectionStatus.dropped,
          allowDecrease: true,
        );

        final pendingMap = implicitData['bangumiPendingProgress'] as Map;
        expect((pendingMap[keyFor(first)] as Map).keys, ['vol_status']);
        expect((pendingMap[keyFor(second)] as Map).keys, ['vol_status']);
        expect(pendingMap[keyFor(otherAccount)], {'ep_status': foreignPending});
        expect(pendingMap[keyFor(otherSubject)], {
          'ep_status': unrelatedPending,
        });
        for (final value in service.bindingsForSubject(42)) {
          expect(value.lastRemoteEpisode, 5);
          expect(value.rating, 8);
          expect(value.collectionStatus, BangumiCollectionStatus.dropped);
        }
        await service.retryPending(bindingKey: keyFor(second));
        expect(
          gateway.patchFields.where(
            (fields) => fields.containsKey('ep_status'),
          ),
          [
            {'ep_status': 5, 'rate': 8, 'type': 5},
          ],
        );
      },
    );

    test('manual no-op progress also supersedes sibling pending', () async {
      second = second.copyWith(progressMode: BangumiProgressMode.episode);
      setBindings([first, second]);
      implicitData['bangumiPendingProgress'] = {
        keyFor(second): {'ep_status': pending('ep_status', 30)},
      };

      await service.updateManual(
        sourceKey: first.sourceKey,
        comicId: first.comicId,
        field: BangumiProgressField.episode,
        progress: 12,
        rating: null,
        allowDecrease: false,
      );

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(gateway.patchFields, isEmpty);
    });

    test('rating-only update retains sibling progress pending', () async {
      final queued = {'vol_status': pending('vol_status', 8)};
      implicitData['bangumiPendingProgress'] = {keyFor(second): queued};

      await service.updateManual(
        sourceKey: first.sourceKey,
        comicId: first.comicId,
        field: null,
        progress: null,
        rating: 9,
        allowDecrease: false,
      );

      expect(
        (implicitData['bangumiPendingProgress'] as Map)[keyFor(second)],
        queued,
      );
      expect(service.bindingFor(second.sourceKey, second.comicId)!.rating, 9);
    });

    test(
      'completion includes both dimensions from compatible sibling pending',
      () async {
        final otherAccount = first.copyWith(comicId: 'other-account');
        setBindings([first, second, otherAccount]);
        final foreignPending = pending('ep_status', 99, username: 'bob');
        implicitData['bangumiPendingProgress'] = {
          keyFor(first): {'ep_status': pending('ep_status', 35)},
          keyFor(second): {'vol_status': pending('vol_status', 8)},
          keyFor(otherAccount): {'ep_status': foreignPending},
        };
        gateway.subjects[42] = subject();

        await service.updateManual(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          field: null,
          progress: null,
          rating: null,
          collectionStatus: BangumiCollectionStatus.completed,
          allowDecrease: false,
        );

        expect(gateway.patchFields.single, {
          'type': 2,
          'ep_status': 35,
          'vol_status': 8,
        });
        expect(implicitData['bangumiPendingProgress'], {
          keyFor(otherAccount): {'ep_status': foreignPending},
        });
        for (final value in service.bindingsForSubject(42)) {
          expect(value.lastRemoteEpisode, 35);
          expect(value.lastRemoteVolume, 8);
          expect(value.totalEpisodes, 24);
          expect(value.totalVolumes, 4);
          expect(value.collectionStatus, BangumiCollectionStatus.completed);
        }
      },
    );

    test(
      'remote manual success clears sibling pending when local save fails',
      () async {
        second = second.copyWith(progressMode: BangumiProgressMode.episode);
        setBindings([first, second]);
        implicitData['bangumiPendingProgress'] = {
          keyFor(second): {'ep_status': pending('ep_status', 30)},
        };
        failSave = true;

        await expectLater(
          service.updateManual(
            sourceKey: first.sourceKey,
            comicId: first.comicId,
            field: BangumiProgressField.episode,
            progress: 5,
            rating: null,
            allowDecrease: true,
          ),
          throwsA(isA<BangumiLocalPersistenceException>()),
        );

        expect(implicitData['bangumiPendingProgress'], isEmpty);
        expect(
          service
              .bindingFor(second.sourceKey, second.comicId)!
              .lastRemoteEpisode,
          5,
        );
      },
    );

    test(
      'confirmed no-op clears sibling pending even if cache saving fails',
      () async {
        second = second.copyWith(progressMode: BangumiProgressMode.episode);
        setBindings([first, second]);
        implicitData['bangumiPendingProgress'] = {
          keyFor(second): {'ep_status': pending('ep_status', 30)},
        };
        failSave = true;

        await expectLater(
          service.updateManual(
            sourceKey: first.sourceKey,
            comicId: first.comicId,
            field: BangumiProgressField.episode,
            progress: 12,
            rating: null,
            allowDecrease: false,
          ),
          throwsStateError,
        );

        expect(implicitData['bangumiPendingProgress'], isEmpty);
        expect(gateway.patchFields, isEmpty);
      },
    );

    test('failed manual upload keeps pending on every source', () async {
      second = second.copyWith(progressMode: BangumiProgressMode.episode);
      setBindings([first, second]);
      final queued = {
        keyFor(first): {'ep_status': pending('ep_status', 20)},
        keyFor(second): {'ep_status': pending('ep_status', 30)},
      };
      implicitData['bangumiPendingProgress'] = queued;
      gateway.patchError = const BangumiApiException(503, 'offline');

      await expectLater(
        service.updateManual(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          field: BangumiProgressField.episode,
          progress: 5,
          rating: null,
          allowDecrease: true,
        ),
        throwsA(isA<BangumiApiException>()),
      );

      expect(implicitData['bangumiPendingProgress'], queued);
      expect(service.bindingsForSubject(42), [first, second]);
    });

    test(
      'automatic confirmation clears only satisfied compatible pending',
      () async {
        second = second.copyWith(progressMode: BangumiProgressMode.episode);
        final higher = first.copyWith(comicId: 'higher');
        final otherAccount = first.copyWith(comicId: 'other-account');
        setBindings([first, second, higher, otherAccount]);
        final foreignPending = pending('ep_status', 9, username: 'bob');
        implicitData['bangumiPendingProgress'] = {
          keyFor(second): {'ep_status': pending('ep_status', 10)},
          keyFor(higher): {'ep_status': pending('ep_status', 20)},
          keyFor(otherAccount): {'ep_status': foreignPending},
        };

        await service.onChapterCompleted(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          chapterTitle: '第 7 话',
        );

        expect(gateway.patchFields, isEmpty);
        expect((implicitData['bangumiPendingProgress'] as Map).keys, [
          keyFor(higher),
          keyFor(otherAccount),
        ]);
        await service.retryPending(bindingKey: keyFor(higher));
        expect(gateway.patchFields.single, {'ep_status': 20});
        expect(
          service
              .bindingsForSubject(42)
              .map((value) => value.lastRemoteEpisode),
          everyElement(20),
        );
        expect(implicitData['bangumiPendingProgress'], {
          keyFor(otherAccount): {'ep_status': foreignPending},
        });
      },
    );

    test(
      'concurrent source uploads remain serial and never lower progress',
      () async {
        second = second.copyWith(progressMode: BangumiProgressMode.episode);
        setBindings([first, second]);
        gateway.collection = collection(epStatus: 1, rate: 8);
        gateway.getCollectionBlocker = Completer<void>();
        final firstUpload = service.onChapterCompleted(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          chapterTitle: '第 18 话',
        );
        await pumpEventQueue();
        final secondUpload = service.onChapterCompleted(
          sourceKey: second.sourceKey,
          comicId: second.comicId,
          chapterTitle: '第 12 话',
        );
        expect(gateway.collectionCalls, hasLength(1));
        gateway.getCollectionBlocker!.complete();
        await Future.wait([firstUpload, secondUpload]);

        expect(gateway.patchFields, [
          {'ep_status': 18},
        ]);
        expect(
          service
              .bindingsForSubject(42)
              .map((value) => value.lastRemoteEpisode),
          everyElement(18),
        );
        expect(service.bindingFor(second.sourceKey, second.comicId)!.rating, 8);
      },
    );
  });

  group('automatic chapter progress upload', () {
    late Map<String, dynamic> implicitData;
    late List<RecordingTimer> timers;
    late DateTime now;
    var implicitWrites = 0;

    BangumiService automaticService() => BangumiService.forTesting(
      gatewayFactory: (_) => gateway,
      saveSettings: () async => saveCount++,
      implicitData: implicitData,
      writeImplicitData: () => implicitWrites++,
      now: () => now,
      timerFactory: (duration, callback) {
        final timer = RecordingTimer(duration, callback);
        timers.add(timer);
        return timer;
      },
    );

    setUp(() {
      implicitData = <String, dynamic>{};
      timers = [];
      now = DateTime.utc(2026, 8, 30, 12);
      implicitWrites = 0;
    });

    test(
      'does not call the network when automatic upload is disabled',
      () async {
        connectSettings();
        appdata.settings['bangumiAutoSyncEnabled'] = false;
        setBinding(binding());

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
      },
    );

    test('does not call the network when disconnected or unbound', () async {
      final automatic = automaticService();
      await automatic.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 12 话',
      );

      connectSettings();
      await automatic.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 12 话',
      );

      expect(gateway.collectionCalls, isEmpty);
      expect(gateway.patchFields, isEmpty);
    });

    test(
      'uploads the parser-selected episode, volume, and auto fields',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1, volStatus: 1);
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        await automatic.updateMode(
          'source',
          'comic',
          BangumiProgressMode.volume,
        );
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 3 卷',
        );
        await automatic.updateMode('source', 'comic', BangumiProgressMode.auto);
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );

        expect(gateway.patchFields, [
          {'ep_status': 12},
          {'vol_status': 3},
          {'ep_status': 13},
        ]);
      },
    );

    test(
      'skips ambiguous and unreliable chapter titles without a request',
      () async {
        connectSettings();
        setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 3 卷 第 12 话',
        );
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12.5 话',
        );
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '番外',
        );

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
      },
    );

    test(
      'fetches latest collection and never patches lower or equal progress',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 12);
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 11 话',
        );
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect(gateway.collectionCalls, hasLength(2));
        expect(gateway.patchFields, isEmpty);
        expect(automatic.bindingFor('source', 'comic')!.lastRemoteEpisode, 12);
      },
    );

    test(
      'patches higher progress with only the required status change',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 11, type: 1);

        final automatic = automaticService();
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect(gateway.patchFields.single, {'ep_status': 12, 'type': 3});
        expect(
          automatic.bindingFor('source', 'comic')!.collectionStatus,
          BangumiCollectionStatus.reading,
        );
      },
    );

    for (final collectionType in [4, 5]) {
      test(
        'advancing collection type $collectionType changes it to reading',
        () async {
          connectSettings();
          setBinding(binding());
          gateway.collection = collection(epStatus: 11, type: collectionType);

          await automaticService().onChapterCompleted(
            sourceKey: 'source',
            comicId: 'comic',
            chapterTitle: '第 12 话',
          );

          expect(gateway.patchFields.single, {'ep_status': 12, 'type': 3});
        },
      );
    }

    test(
      'marks a known total complete and leaves completed type unchanged',
      () async {
        connectSettings();
        setBinding(binding(totalEpisodes: 12));
        gateway.collection = collection(epStatus: 11, type: 3);
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        gateway.collection = collection(epStatus: 12, type: 2);
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );

        expect(gateway.patchFields, [
          {'ep_status': 12, 'type': 2},
          {'ep_status': 13},
        ]);
        expect(
          automatic.bindingFor('source', 'comic')!.collectionStatus,
          BangumiCollectionStatus.completed,
        );
      },
    );

    test(
      'retryable automatic failures are swallowed and queued locally',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'unavailable');

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        final pending = implicitData['bangumiPendingProgress'] as Map;
        expect(pending[bangumiBindingKey('source', 'comic')]['ep_status'], {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        });
        expect(implicitWrites, 1);
      },
    );

    test(
      'pending progress is discarded after a synced subject replacement',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        gateway.patchError = null;
        gateway.collectionCalls.clear();
        gateway.patchFields.clear();
        setBinding(binding().copyWith(subjectId: 99));

        await automatic.retryPending();

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'pending progress is discarded after a synced account replacement',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        gateway.patchError = null;
        gateway.collectionCalls.clear();
        gateway.patchFields.clear();
        appdata.settings['bangumiUsername'] = 'bob';

        await automatic.retryPending();

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'an in-flight upload cannot overwrite a synced binding replacement',
      () async {
        connectSettings();
        final original = binding(lastRemoteEpisode: 1);
        final synced = original.copyWith(subjectId: 99, lastRemoteEpisode: 20);
        setBinding(original);
        gateway.collection = collection(epStatus: 1);
        gateway.getCollectionBlocker = Completer<void>();
        final automatic = automaticService();

        final upload = automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        await pumpEventQueue();
        setBinding(synced);
        gateway.getCollectionBlocker!.complete();
        await upload;

        expect(automatic.bindingFor('source', 'comic'), synced);
        expect(implicitData['bangumiPendingProgress'], isNull);
      },
    );

    test(
      'non-retryable automatic failures do not create a pending item',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(400, 'bad request');

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect(implicitData['bangumiPendingProgress'], isNull);
        expect(implicitWrites, 0);
      },
    );

    test(
      'compresses retryable failures to the largest value and increases backoff',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(null, 'offline');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        now = now.add(const Duration(minutes: 5));
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 15 话',
        );

        final pending = implicitData['bangumiPendingProgress'] as Map;
        expect(pending[bangumiBindingKey('source', 'comic')]['ep_status'], {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 15,
          'attempts': 1,
          'nextAttemptAt': now
              .add(const Duration(minutes: 10))
              .millisecondsSinceEpoch,
        });
      },
    );

    test(
      'retains a four-times-failed item without scheduling another timer',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'unavailable');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        for (var attempt = 0; attempt < 4; attempt++) {
          now = now.add(const Duration(minutes: 40));
          await automatic.onChapterCompleted(
            sourceKey: 'source',
            comicId: 'comic',
            chapterTitle: '第 12 话',
          );
        }

        final pending = implicitData['bangumiPendingProgress'] as Map;
        expect(
          (pending[bangumiBindingKey('source', 'comic')]['ep_status']
              as Map)['attempts'],
          4,
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
    );

    test(
      'initialization replays ready pending progress and clears it on success',
      () async {
        connectSettings();
        setBinding(binding(lastRemoteEpisode: 1));
        gateway.collection = collection(epStatus: 1);
        implicitData['bangumiPendingProgress'] = {
          bangumiBindingKey('source', 'comic'): {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 1,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.initialize();

        expect(gateway.patchFields.single, {'ep_status': 12});
        expect(implicitData['bangumiPendingProgress'], isEmpty);
        expect(automatic.bindingFor('source', 'comic')!.lastRemoteEpisode, 12);
      },
    );

    test(
      'next completion retries its pending item before uploading newer progress',
      () async {
        connectSettings();
        setBinding(binding(lastRemoteEpisode: 1));
        gateway.collection = collection(epStatus: 1);
        implicitData['bangumiPendingProgress'] = {
          bangumiBindingKey('source', 'comic'): {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 1,
            'nextAttemptAt': now
                .add(const Duration(hours: 1))
                .millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );

        expect(gateway.patchFields, [
          {'ep_status': 12},
          {'ep_status': 13},
        ]);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'mode changes and unbinding clear no-longer-applicable pending items',
      () async {
        setBinding(binding());
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 1,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.updateMode(
          'source',
          'comic',
          BangumiProgressMode.volume,
        );
        expect(implicitData['bangumiPendingProgress'], isEmpty);

        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'vol_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 3,
            'attempts': 1,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        await automatic.unbind('source', 'comic');
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test('dispose cancels the service retry timer', () async {
      connectSettings();
      setBinding(binding());
      implicitData['bangumiPendingProgress'] = {
        bangumiBindingKey('source', 'comic'): {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 1,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        },
      };
      final automatic = automaticService();

      await automatic.initialize();
      automatic.dispose();

      expect(timers.single.cancelled, isTrue);
    });

    test(
      'connection lifecycle schedules pending work only while connected',
      () async {
        setBinding(binding());
        implicitData['bangumiPendingProgress'] = {
          bangumiBindingKey('source', 'comic'): {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 1,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.initialize();
        expect(timers, isEmpty);

        await automatic.connect('token');
        expect(timers, hasLength(1));
        expect(timers.single.isActive, isTrue);

        await automatic.disconnect();
        expect(timers.single.cancelled, isTrue);
      },
    );

    test('observed synced auto switch restarts the pending timer', () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 1);
      gateway.patchError = const BangumiApiException(503, 'offline');
      final automatic = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        implicitData: implicitData,
        writeImplicitData: () => implicitWrites++,
        now: () => now,
        timerFactory: (duration, callback) {
          final timer = RecordingTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        observeSettings: true,
      );
      addTearDown(automatic.dispose);

      await automatic.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 12 话',
      );
      expect(timers.where((timer) => timer.isActive), hasLength(1));

      appdata.settings['bangumiAutoSyncEnabled'] = false;
      await pumpEventQueue();
      expect(timers.where((timer) => timer.isActive), isEmpty);

      gateway.patchError = null;
      appdata.settings['bangumiAutoSyncEnabled'] = true;
      await pumpEventQueue();
      expect(timers.where((timer) => timer.isActive), hasLength(1));
    });

    test(
      'automatic switch blocks initialization and timer retries but not explicit retry',
      () async {
        connectSettings();
        setBinding(binding(lastRemoteEpisode: 1));
        gateway.collection = collection(epStatus: 1);
        appdata.settings['bangumiAutoSyncEnabled'] = false;
        implicitData['bangumiPendingProgress'] = {
          bangumiBindingKey('source', 'comic'): {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.initialize();
        expect(gateway.collectionCalls, isEmpty);
        expect(timers, isEmpty);
        await automatic.retryPending();
        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
      },
    );

    test(
      'remote success clears pending even when binding persistence fails',
      () async {
        connectSettings();
        setBinding(binding(lastRemoteEpisode: 1));
        gateway.collection = collection(epStatus: 1);
        implicitData['bangumiPendingProgress'] = {
          bangumiBindingKey('source', 'comic'): {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final failing = BangumiService.forTesting(
          gatewayFactory: (_) => gateway,
          saveSettings: () async => throw StateError('disk full'),
          implicitData: implicitData,
          writeImplicitData: () => implicitWrites++,
          now: () => now,
          timerFactory: (duration, callback) =>
              RecordingTimer(duration, callback),
        );

        await failing.retryPending();

        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'initial failure starts at zero and four retry failures use 10/20/40 delays',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'unavailable');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        expect(
          ((implicitData['bangumiPendingProgress'] as Map).values.single
              as Map)['ep_status'],
          {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        );
        for (final delay in [10, 20, 40, 40]) {
          now = now.add(Duration(minutes: delay));
          await automatic.initialize();
        }
        expect(
          (((implicitData['bangumiPendingProgress'] as Map).values.single
                  as Map)['ep_status']
              as Map)['attempts'],
          4,
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
    );

    test(
      'bind clears stale pending only after it persists its binding',
      () async {
        connectSettings();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };

        await automaticService().bind(
          sourceKey: 'source',
          comicId: 'comic',
          subject: subject(),
          mode: BangumiProgressMode.episode,
        );
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test('incompatible pending mode is cleaned before retrying', () async {
      connectSettings();
      setBinding(binding().copyWith(progressMode: BangumiProgressMode.volume));
      final key = bangumiBindingKey('source', 'comic');
      implicitData['bangumiPendingProgress'] = {
        key: {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now.millisecondsSinceEpoch,
        },
      };

      await automaticService().initialize();

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(gateway.collectionCalls, isEmpty);
    });

    test(
      'manual confirmed progress clears matching automatic pending after remote success',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 12, rate: 6);
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 15,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };

        await automaticService().updateManual(
          sourceKey: 'source',
          comicId: 'comic',
          field: BangumiProgressField.episode,
          progress: 10,
          rating: 6,
          allowDecrease: true,
        );

        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test('deterministic retry errors discard the due pending item', () async {
      connectSettings();
      setBinding(binding());
      final key = bangumiBindingKey('source', 'comic');
      implicitData['bangumiPendingProgress'] = {
        key: {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now.millisecondsSinceEpoch,
        },
      };

      await automaticService().initialize();

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(timers.where((timer) => timer.isActive), isEmpty);
    });

    test(
      'an unparseable chapter still replays a due pending progress',
      () async {
        connectSettings();
        setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
        gateway.collection = collection(epStatus: 1);
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '番外',
        );

        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'auto mode preserves either pending field while explicit mode keeps only its field',
      () async {
        setBinding(
          binding().copyWith(progressMode: BangumiProgressMode.episode),
        );
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        await automatic.updateMode('source', 'comic', BangumiProgressMode.auto);
        expect(implicitData['bangumiPendingProgress'], isNotEmpty);
        await automatic.updateMode(
          'source',
          'comic',
          BangumiProgressMode.volume,
        );
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'retry queued behind mode change rereads the binding before sending',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        final refresh = automatic.refresh('source', 'comic');
        await pumpEventQueue();
        expect(gateway.collectionCalls, hasLength(1));
        final modeChange = automatic.updateMode(
          'source',
          'comic',
          BangumiProgressMode.volume,
        );
        final retry = automatic.retryPending();
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, modeChange, retry]);

        expect(gateway.collectionCalls, hasLength(1));
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'retry queued behind unbind rereads the binding before sending',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();

        final refresh = automatic.refresh('source', 'comic');
        await pumpEventQueue();
        expect(gateway.collectionCalls, hasLength(1));
        final unbind = automatic.unbind('source', 'comic');
        final retry = automatic.retryPending();
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, unbind, retry]);

        expect(gateway.collectionCalls, hasLength(1));
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'queued automatic upload observes a disabled switch after the binding lock',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection();
        gateway.getCollectionBlocker = Completer<void>();
        final automatic = automaticService();
        final refresh = automatic.refresh('source', 'comic');
        await pumpEventQueue();
        final upload = automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        appdata.settings['bangumiAutoSyncEnabled'] = false;
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, upload]);

        expect(gateway.collectionCalls, hasLength(1));
        expect(gateway.patchFields, isEmpty);
      },
    );

    test(
      'queued explicit retry observes disconnect after the binding lock',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection();
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        final refresh = automatic.refresh('source', 'comic');
        final retry = automatic.retryPending();
        var disconnected = false;
        final disconnect = automatic.disconnect().then(
          (_) => disconnected = true,
        );
        await pumpEventQueue();
        expect(disconnected, isFalse);
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, disconnect, retry]);

        expect(gateway.collectionCalls, hasLength(1));
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isNotEmpty);
      },
    );

    test(
      'retry queued behind a compatible mode change keeps the pending field',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(volStatus: 1);
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'vol_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 3,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        final refresh = automatic.refresh('source', 'comic');
        await pumpEventQueue();
        final mode = automatic.updateMode(
          'source',
          'comic',
          BangumiProgressMode.volume,
        );
        final retry = automatic.retryPending();
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, mode, retry]);

        expect(gateway.collectionCalls, hasLength(2));
        expect(gateway.patchFields, [
          {'vol_status': 3},
        ]);
      },
    );

    test(
      'queued initialize observes disabled automatic sync after the binding lock',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection();
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        final refresh = automatic.refresh('source', 'comic');
        await pumpEventQueue();
        final initialize = automatic.initialize();
        appdata.settings['bangumiAutoSyncEnabled'] = false;
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, initialize]);

        expect(gateway.collectionCalls, hasLength(1));
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isNotEmpty);
      },
    );

    test(
      'queued initialize rereads a retry backoff before sending again',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'unavailable');
        gateway.getCollectionBlocker = Completer<void>();
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        final refresh = automatic.refresh('source', 'comic');
        final completion = automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );
        await pumpEventQueue();
        final initialize = automatic.initialize();
        gateway.getCollectionBlocker!.complete();
        await Future.wait([refresh, completion, initialize]);

        expect(gateway.collectionCalls, hasLength(2));
        expect(gateway.patchFields, hasLength(1));
        final pending =
            (implicitData['bangumiPendingProgress'] as Map)[key] as Map;
        expect((pending['ep_status'] as Map)['attempts'], 1);
        expect(
          timers.where((timer) => timer.isActive).single.duration,
          const Duration(minutes: 10),
        );
      },
    );

    test(
      'initialization removes pending entries without a valid binding',
      () async {
        connectSettings();
        final key = bangumiBindingKey('source', 'comic');
        for (final rawBinding in [null, <String, dynamic>{}]) {
          appdata.settings['bangumiBindings'] = rawBinding == null
              ? <String, dynamic>{}
              : <String, dynamic>{key: rawBinding};
          implicitData['bangumiPendingProgress'] = {
            key: {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 1,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          };
          timers.clear();

          await automaticService().initialize();

          expect(implicitData['bangumiPendingProgress'], isEmpty);
          expect(timers, isEmpty);
        }
      },
    );

    test(
      'initialization removes pending entries with a mismatched binding key',
      () async {
        connectSettings();
        final key = bangumiBindingKey('source', 'comic');
        appdata.settings['bangumiBindings'] = {
          key: binding().copyWith(comicId: 'another-comic').toJson(),
        };
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };

        await automaticService().initialize();

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'auto mode retains independent episode and volume pending entries',
      () async {
        connectSettings();
        setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
        gateway.collection = collection(epStatus: 1, volStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'vol_status': {
              'field': 'vol_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 3,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect((implicitData['bangumiPendingProgress'] as Map)[key], {
          'ep_status': {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
          'vol_status': {
            'field': 'vol_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 3,
            'attempts': 1,
            'nextAttemptAt': now
                .add(const Duration(minutes: 10))
                .millisecondsSinceEpoch,
          },
        });
      },
    );

    test(
      'explicit retry surfaces retryable and deterministic API errors',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        };
        gateway.patchError = const BangumiApiException(503, 'offline');
        final automatic = automaticService();

        await expectLater(
          automatic.retryPending(),
          throwsA(isA<BangumiApiException>()),
        );
        gateway.patchError = const BangumiApiException(400, 'invalid');
        await expectLater(
          automatic.retryPending(),
          throwsA(isA<BangumiApiException>()),
        );
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'authentication failure pauses startup replay before another binding',
      () async {
        connectSettings();
        final first = binding();
        final second = binding().copyWith(
          sourceKey: 'source-two',
          comicId: 'comic-two',
          subjectId: 2,
        );
        setBindings([first, second]);
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(401, 'expired token');
        final firstKey = bangumiBindingKey(first.sourceKey, first.comicId);
        final secondKey = bangumiBindingKey(second.sourceKey, second.comicId);
        implicitData['bangumiPendingProgress'] = {
          firstKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
          secondKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 2,
              'username': 'alice',
              'value': 8,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().initialize();

        expect(gateway.collectionCalls, [('alice', first.subjectId)]);
        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(
          implicitData['bangumiPendingProgress'],
          containsPair(firstKey, isNotNull),
        );
        expect(
          implicitData['bangumiPendingProgress'],
          containsPair(secondKey, isNotNull),
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
    );

    test(
      'authentication failure queues the current automatic progress',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(403, 'forbidden');
        final key = bangumiBindingKey('source', 'comic');

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect((implicitData['bangumiPendingProgress'] as Map)[key], {
          'ep_status': {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        });
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
    );

    test(
      'authentication pause merges later automatic progress without another request',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(401, 'expired token');
        final key = bangumiBindingKey('source', 'comic');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        expect(automatic.isAuthenticationPaused, isTrue);
        gateway.patchError = null;
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );

        expect(gateway.collectionCalls, [('alice', 42)]);
        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(
          (((implicitData['bangumiPendingProgress'] as Map)[key]
                  as Map)['ep_status']
              as Map)['value'],
          13,
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
        await automatic.disconnect();
        expect(automatic.isAuthenticationPaused, isFalse);
      },
    );

    test(
      'synced credentials resume an authentication-paused completion',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(401, 'expired token');
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        gateway.patchError = null;
        appdata.settings['bangumiAccessToken'] = 'synced-token';
        appdata.settings['bangumiUsername'] = 'bob';
        await automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 13 话',
        );

        expect(automatic.isAuthenticationPaused, isFalse);
        expect(gateway.collectionCalls, [('alice', 42), ('bob', 42)]);
        expect(gateway.patchFields, [
          {'ep_status': 12},
          {'ep_status': 13},
        ]);
      },
    );

    test('observed synced credentials clear an authentication pause', () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 1);
      gateway.patchError = const BangumiApiException(401, 'expired token');
      final automatic = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        implicitData: implicitData,
        writeImplicitData: () => implicitWrites++,
        now: () => now,
        timerFactory: (duration, callback) {
          final timer = RecordingTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
        observeSettings: true,
      );
      addTearDown(automatic.dispose);

      await automatic.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 12 话',
      );
      expect(automatic.isAuthenticationPaused, isTrue);

      gateway.patchError = null;
      appdata.settings['bangumiAccessToken'] = 'synced-token';
      appdata.settings['bangumiUsername'] = 'bob';
      await pumpEventQueue();

      expect(automatic.isAuthenticationPaused, isFalse);
      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(gateway.collectionCalls, [('alice', 42)]);
    });

    test(
      'stale authentication failure cannot pause synced credentials',
      () async {
        connectSettings();
        setBinding(binding());
        final oldGateway = FakeBangumiGateway()
          ..collection = collection(epStatus: 1)
          ..getCollectionBlocker = Completer<void>()
          ..getCollectionError = const BangumiApiException(
            401,
            'expired token',
          );
        final newGateway = FakeBangumiGateway()
          ..collection = collection(epStatus: 1);
        final automatic = BangumiService.forTesting(
          gatewayFactory: (token) =>
              token == 'synced-token' ? newGateway : oldGateway,
          implicitData: implicitData,
          writeImplicitData: () => implicitWrites++,
          now: () => now,
          timerFactory: (duration, callback) {
            final timer = RecordingTimer(duration, callback);
            timers.add(timer);
            return timer;
          },
          observeSettings: true,
        );
        addTearDown(automatic.dispose);

        final upload = automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        await pumpEventQueue();
        appdata.settings['bangumiAccessToken'] = 'synced-token';
        await pumpEventQueue();
        oldGateway.getCollectionBlocker!.complete();
        await upload;
        await pumpEventQueue();

        expect(automatic.isAuthenticationPaused, isFalse);
        await automatic.retryPending();
        expect(newGateway.collectionCalls, [('alice', 42)]);
        expect(newGateway.patchFields, [
          {'ep_status': 12},
        ]);
      },
    );

    test(
      'a successful explicit retry resumes due work and schedules future work',
      () async {
        connectSettings();
        final first = binding();
        final second = binding().copyWith(
          sourceKey: 'source-two',
          comicId: 'comic-two',
          subjectId: 2,
        );
        final future = binding().copyWith(
          sourceKey: 'source-three',
          comicId: 'comic-three',
          subjectId: 3,
        );
        setBindings([first, second, future]);
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(403, 'expired token');
        final secondKey = bangumiBindingKey(second.sourceKey, second.comicId);
        final futureKey = bangumiBindingKey(future.sourceKey, future.comicId);
        final automatic = automaticService();

        await automatic.onChapterCompleted(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          chapterTitle: '第 12 话',
        );
        implicitData['bangumiPendingProgress'] = {
          ...(implicitData['bangumiPendingProgress'] as Map),
          secondKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 2,
              'username': 'alice',
              'value': 13,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
          futureKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 3,
              'username': 'alice',
              'value': 6,
              'attempts': 0,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          },
        };
        gateway.patchFields.clear();
        gateway.patchError = null;

        await automatic.retryPending();

        expect(gateway.patchFields, [
          {'ep_status': 12},
          {'ep_status': 13},
        ]);
        expect((implicitData['bangumiPendingProgress'] as Map), {
          futureKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 3,
              'username': 'alice',
              'value': 6,
              'attempts': 0,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          },
        });
        expect(timers.where((timer) => timer.isActive), hasLength(1));
        expect(
          timers.where((timer) => timer.isActive).single.duration,
          const Duration(minutes: 5),
        );
      },
    );

    test(
      'a remotely successful explicit retry resumes timers when local persistence fails',
      () async {
        connectSettings();
        final first = binding();
        final future = binding().copyWith(
          sourceKey: 'source-two',
          comicId: 'comic-two',
          subjectId: 2,
        );
        setBindings([first, future]);
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(401, 'expired token');
        final futureKey = bangumiBindingKey(future.sourceKey, future.comicId);
        var failSave = false;
        final automatic = BangumiService.forTesting(
          gatewayFactory: (_) => gateway,
          saveSettings: () async {
            if (failSave) throw StateError('save failed');
          },
          implicitData: implicitData,
          writeImplicitData: () => implicitWrites++,
          now: () => now,
          timerFactory: (duration, callback) {
            final timer = RecordingTimer(duration, callback);
            timers.add(timer);
            return timer;
          },
        );

        await automatic.onChapterCompleted(
          sourceKey: first.sourceKey,
          comicId: first.comicId,
          chapterTitle: '第 12 话',
        );
        implicitData['bangumiPendingProgress'] = {
          ...(implicitData['bangumiPendingProgress'] as Map),
          futureKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 2,
              'username': 'alice',
              'value': 6,
              'attempts': 0,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          },
        };
        gateway.patchFields.clear();
        gateway.patchError = null;
        failSave = true;

        await automatic.retryPending();

        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect((implicitData['bangumiPendingProgress'] as Map), {
          futureKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 2,
              'username': 'alice',
              'value': 6,
              'attempts': 0,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          },
        });
        expect(timers.where((timer) => timer.isActive), hasLength(1));
      },
    );

    test(
      'a successful reconnect resumes an authentication-paused queue',
      () async {
        final oldGateway = FakeBangumiGateway()
          ..collection = collection(epStatus: 1)
          ..patchError = const BangumiApiException(401, 'expired token');
        final newGateway = FakeBangumiGateway()
          ..user = const BangumiUser('alice', 'Alice')
          ..collection = collection(epStatus: 1);
        connectSettings();
        setBinding(binding());
        final switching = BangumiService.forTesting(
          gatewayFactory: (token) =>
              token == 'new-token' ? newGateway : oldGateway,
          saveSettings: () async => saveCount++,
          implicitData: implicitData,
          writeImplicitData: () => implicitWrites++,
          now: () => now,
          timerFactory: (duration, callback) {
            final timer = RecordingTimer(duration, callback);
            timers.add(timer);
            return timer;
          },
        );

        await switching.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        await switching.connect('new-token');
        await switching.retryPending();

        expect(newGateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'startup retries an exhausted pending item despite its future backoff',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 4,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 40))
                  .millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().initialize();

        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(implicitData['bangumiPendingProgress'], isEmpty);
      },
    );

    test(
      'startup retries each exhausted field only once for an auto binding',
      () async {
        connectSettings();
        setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
        gateway.collection = collection(epStatus: 1, volStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 4,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 40))
                  .millisecondsSinceEpoch,
            },
            'vol_status': {
              'field': 'vol_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 3,
              'attempts': 4,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 40))
                  .millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().initialize();

        expect(gateway.patchFields, [
          {'ep_status': 12},
          {'vol_status': 3},
        ]);
        final pending =
            (implicitData['bangumiPendingProgress'] as Map)[key] as Map;
        expect((pending['ep_status'] as Map)['attempts'], 5);
        expect((pending['vol_status'] as Map)['attempts'], 5);
      },
    );

    test(
      'startup keeps a non-exhausted pending item in its future backoff',
      () async {
        connectSettings();
        setBinding(binding());
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 3,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 40))
                  .millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().initialize();

        expect(gateway.collectionCalls, isEmpty);
        expect((implicitData['bangumiPendingProgress'] as Map)[key], isNotNull);
      },
    );

    test(
      'startup cleans invalid canonical siblings without dropping a valid item',
      () async {
        connectSettings();
        setBinding(binding());
        final key = bangumiBindingKey('source', 'comic');
        final valid = {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        };
        implicitData['bangumiPendingProgress'] = {
          key: {
            'ep_status': valid,
            'vol_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 3,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().initialize();

        expect(gateway.collectionCalls, isEmpty);
        expect((implicitData['bangumiPendingProgress'] as Map)[key], {
          'ep_status': valid,
        });
        expect(implicitWrites, greaterThanOrEqualTo(1));
      },
    );

    test(
      'a timer skips exhausted work when another pending item becomes due',
      () async {
        connectSettings();
        final exhausted = binding();
        final due = binding().copyWith(
          sourceKey: 'source-two',
          comicId: 'comic-two',
          subjectId: 2,
        );
        setBindings([exhausted, due]);
        final exhaustedKey = bangumiBindingKey(
          exhausted.sourceKey,
          exhausted.comicId,
        );
        final dueKey = bangumiBindingKey(due.sourceKey, due.comicId);
        implicitData['bangumiPendingProgress'] = {
          exhaustedKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 3,
              'nextAttemptAt': now
                  .add(const Duration(minutes: 5))
                  .millisecondsSinceEpoch,
            },
          },
        };
        final automatic = automaticService();
        await automatic.initialize();
        implicitData['bangumiPendingProgress'] = {
          ...(implicitData['bangumiPendingProgress'] as Map),
          exhaustedKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 12,
              'attempts': 4,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
          dueKey: {
            'ep_status': {
              'field': 'ep_status',
              'subjectId': 2,
              'username': 'alice',
              'value': 8,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };
        gateway.collection = collection(epStatus: 1);

        timers.single.fire();
        await pumpEventQueue();

        expect(gateway.collectionCalls, [('alice', due.subjectId)]);
        expect(gateway.patchFields, [
          {'ep_status': 8},
        ]);
        expect(
          (implicitData['bangumiPendingProgress'] as Map).containsKey(
            exhaustedKey,
          ),
          isTrue,
        );
      },
    );

    test(
      'queue writes discard invalid canonical siblings instead of repairing them',
      () async {
        connectSettings();
        setBinding(binding().copyWith(progressMode: BangumiProgressMode.auto));
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'vol_status': {
              'field': 'ep_status',
              'subjectId': 42,
              'username': 'alice',
              'value': 99,
              'attempts': 0,
              'nextAttemptAt': now.millisecondsSinceEpoch,
            },
          },
        };

        await automaticService().onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );

        expect((implicitData['bangumiPendingProgress'] as Map)[key], {
          'ep_status': {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        });
      },
    );

    test('field removal discards invalid canonical siblings', () async {
      connectSettings();
      setBinding(binding());
      gateway.collection = collection(epStatus: 1, volStatus: 3, rate: 6);
      final key = bangumiBindingKey('source', 'comic');
      final validEpisode = {
        'field': 'ep_status',
        'subjectId': 42,
        'username': 'alice',
        'value': 12,
        'attempts': 0,
        'nextAttemptAt': now.millisecondsSinceEpoch,
      };
      implicitData['bangumiPendingProgress'] = {
        key: {
          'ep_status': validEpisode,
          'vol_status': {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 99,
            'attempts': 0,
            'nextAttemptAt': now.millisecondsSinceEpoch,
          },
        },
      };

      await automaticService().updateManual(
        sourceKey: 'source',
        comicId: 'comic',
        field: BangumiProgressField.volume,
        progress: 3,
        rating: 6,
        allowDecrease: true,
      );

      expect((implicitData['bangumiPendingProgress'] as Map)[key], {
        'ep_status': validEpisode,
      });
    });

    test('legacy pending without target identity is discarded', () async {
      connectSettings();
      setBinding(binding());
      final key = bangumiBindingKey('source', 'comic');
      implicitData['bangumiPendingProgress'] = {
        key: {
          'field': 'ep_status',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        },
      };

      await automaticService().initialize();

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(gateway.collectionCalls, isEmpty);
      expect(implicitWrites, greaterThanOrEqualTo(1));
    });

    test('fired retry timer uploads an expired pending item', () async {
      connectSettings();
      setBinding(binding(lastRemoteEpisode: 1));
      gateway.collection = collection(epStatus: 1);
      final key = bangumiBindingKey('source', 'comic');
      implicitData['bangumiPendingProgress'] = {
        key: {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        },
      };
      final automatic = automaticService();
      await automatic.initialize();
      now = now.add(const Duration(minutes: 5));

      timers.single.fire();
      await pumpEventQueue();

      expect(gateway.patchFields, [
        {'ep_status': 12},
      ]);
      expect(implicitData['bangumiPendingProgress'], isEmpty);
    });

    test(
      'failed connection save cancels then restores the pending retry timer',
      () async {
        connectSettings();
        setBinding(binding());
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        };
        final saveBlocker = Completer<void>();
        final saving = BangumiService.forTesting(
          gatewayFactory: (_) => gateway,
          saveSettings: () async {
            await saveBlocker.future;
            throw StateError('save failed');
          },
          implicitData: implicitData,
          writeImplicitData: () => implicitWrites++,
          now: () => now,
          timerFactory: (duration, callback) {
            final timer = RecordingTimer(duration, callback);
            timers.add(timer);
            return timer;
          },
        );
        await saving.initialize();
        final connect = saving.connect('new-token');
        await pumpEventQueue();
        expect(timers.single.cancelled, isTrue);

        saveBlocker.complete();
        await expectLater(connect, throwsStateError);
        expect(timers.where((timer) => timer.isActive), hasLength(1));
      },
    );

    test('connect waits for a blocked old-account automatic upload', () async {
      final oldGateway = FakeBangumiGateway()
        ..collection = collection(epStatus: 1)
        ..getCollectionBlocker = Completer<void>();
      final newGateway = FakeBangumiGateway()
        ..user = const BangumiUser('new-user', 'New');
      connectSettings();
      setBinding(binding());
      final switching = BangumiService.forTesting(
        gatewayFactory: (token) =>
            token == 'new-token' ? newGateway : oldGateway,
        implicitData: implicitData,
        writeImplicitData: () => implicitWrites++,
        now: () => now,
        timerFactory: (duration, callback) =>
            RecordingTimer(duration, callback),
      );

      final upload = switching.onChapterCompleted(
        sourceKey: 'source',
        comicId: 'comic',
        chapterTitle: '第 12 话',
      );
      await pumpEventQueue();
      expect(oldGateway.collectionCalls, hasLength(1));
      var connected = false;
      final connect = switching
          .connect('new-token')
          .then((_) => connected = true);
      await pumpEventQueue();
      expect(connected, isFalse);
      oldGateway.getCollectionBlocker!.complete();
      await Future.wait([upload, connect]);

      expect(oldGateway.patchFields, [
        {'ep_status': 12},
      ]);
      expect(newGateway.collectionCalls, isEmpty);
      expect(newGateway.patchFields, isEmpty);
      expect(newGateway.currentUserCalls, 1);
      expect(appdata.settings['bangumiUsername'], 'new-user');
    });

    test(
      'disconnect waits for a blocked old-account upload before clearing credentials',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.getCollectionBlocker = Completer<void>();
        final automatic = automaticService();
        final upload = automatic.onChapterCompleted(
          sourceKey: 'source',
          comicId: 'comic',
          chapterTitle: '第 12 话',
        );
        await pumpEventQueue();
        var disconnected = false;
        final disconnect = automatic.disconnect().then(
          (_) => disconnected = true,
        );
        await pumpEventQueue();
        expect(disconnected, isFalse);
        gateway.getCollectionBlocker!.complete();
        await Future.wait([upload, disconnect]);

        expect(gateway.patchFields, [
          {'ep_status': 12},
        ]);
        expect(appdata.settings['bangumiAccessToken'], '');
      },
    );

    test(
      'fired retry timers back off through four failed attempts then stop',
      () async {
        connectSettings();
        setBinding(binding());
        gateway.collection = collection(epStatus: 1);
        gateway.patchError = const BangumiApiException(503, 'offline');
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        await automatic.initialize();

        for (final delay in [5, 10, 20, 40]) {
          now = now.add(Duration(minutes: delay));
          final active = timers.where((timer) => timer.isActive).single;
          active.fire();
          await pumpEventQueue();
        }

        expect(
          (((implicitData['bangumiPendingProgress'] as Map)[key]
                  as Map)['ep_status']
              as Map)['attempts'],
          4,
        );
        expect(timers.where((timer) => timer.isActive), isEmpty);
      },
    );

    test(
      'cancelled disconnect and dispose timers cannot make network calls when fired',
      () async {
        connectSettings();
        setBinding(binding());
        final key = bangumiBindingKey('source', 'comic');
        implicitData['bangumiPendingProgress'] = {
          key: {
            'field': 'ep_status',
            'subjectId': 42,
            'username': 'alice',
            'value': 12,
            'attempts': 0,
            'nextAttemptAt': now
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch,
          },
        };
        final automatic = automaticService();
        await automatic.initialize();
        final disconnectTimer = timers.single;
        await automatic.disconnect();
        disconnectTimer.fire();
        automatic.dispose();

        expect(gateway.collectionCalls, isEmpty);
        expect(gateway.patchFields, isEmpty);
      },
    );

    test('unbind immediately removes malformed pending entries', () async {
      final key = bangumiBindingKey('source', 'comic');
      setBinding(binding());
      implicitData['bangumiPendingProgress'] = {
        key: {'field': 'invalid'},
      };

      await automaticService().unbind('source', 'comic');

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(implicitWrites, 1);
    });

    test('startup cleans malformed pending entries in one write', () async {
      connectSettings();
      implicitData['bangumiPendingProgress'] = {
        for (var index = 0; index < 50; index++) 'broken-$index': 'invalid',
      };

      await automaticService().initialize();

      expect(implicitData['bangumiPendingProgress'], isEmpty);
      expect(implicitWrites, 1);
      expect(timers, isEmpty);
    });

    test('failed disconnect save restores the pending retry timer', () async {
      connectSettings();
      setBinding(binding());
      final key = bangumiBindingKey('source', 'comic');
      implicitData['bangumiPendingProgress'] = {
        key: {
          'field': 'ep_status',
          'subjectId': 42,
          'username': 'alice',
          'value': 12,
          'attempts': 0,
          'nextAttemptAt': now
              .add(const Duration(minutes: 5))
              .millisecondsSinceEpoch,
        },
      };
      final saveBlocker = Completer<void>();
      final saving = BangumiService.forTesting(
        gatewayFactory: (_) => gateway,
        saveSettings: () async {
          await saveBlocker.future;
          throw StateError('save failed');
        },
        implicitData: implicitData,
        writeImplicitData: () => implicitWrites++,
        now: () => now,
        timerFactory: (duration, callback) {
          final timer = RecordingTimer(duration, callback);
          timers.add(timer);
          return timer;
        },
      );
      await saving.initialize();
      final disconnect = saving.disconnect();
      await pumpEventQueue();
      expect(timers.single.cancelled, isTrue);

      saveBlocker.complete();
      await expectLater(disconnect, throwsStateError);
      expect(appdata.settings['bangumiAccessToken'], 'token');
      expect(timers.where((timer) => timer.isActive), hasLength(1));
    });
  });
}

void connectSettings() {
  appdata.settings['bangumiAccessToken'] = 'token';
  appdata.settings['bangumiUsername'] = 'alice';
}

void setBinding(BangumiBinding binding) {
  appdata.settings['bangumiBindings'] = {
    bangumiBindingKey(
      binding.sourceKey,
      binding.comicId,
      scopeId: binding.scopeId,
    ): binding
        .toJson(),
  };
}

void setBindings(Iterable<BangumiBinding> bindings) {
  appdata.settings['bangumiBindings'] = {
    for (final binding in bindings)
      bangumiBindingKey(
        binding.sourceKey,
        binding.comicId,
        scopeId: binding.scopeId,
      ): binding
          .toJson(),
  };
}

BangumiSubject subject({
  int id = 42,
  String title = 'Title',
  String originalTitle = 'Original',
  String nameCn = '',
  String? platform,
  List<String> authors = const [],
  List<String> aliases = const [],
}) => BangumiSubject(
  id: id,
  title: title,
  originalTitle: originalTitle,
  nameCn: nameCn,
  platform: platform,
  authors: authors,
  aliases: aliases,
  coverUrl: 'cover',
  totalEpisodes: 24,
  totalVolumes: 4,
);

BangumiCollection collection({
  int epStatus = 0,
  int volStatus = 3,
  int rate = 0,
  int type = 3,
}) => BangumiCollection(
  type: type,
  rate: rate,
  epStatus: epStatus,
  volStatus: volStatus,
);

BangumiBinding binding({
  int lastRemoteEpisode = 12,
  int lastRemoteVolume = 3,
  int rating = 6,
  BangumiCollectionStatus? collectionStatus = BangumiCollectionStatus.reading,
  int totalEpisodes = 24,
  int totalVolumes = 4,
}) => BangumiBinding(
  sourceKey: 'source',
  comicId: 'comic',
  subjectId: 42,
  subjectTitle: 'Title',
  subjectOriginalTitle: 'Original',
  coverUrl: 'cover',
  progressMode: BangumiProgressMode.episode,
  collectionStatus: collectionStatus,
  totalEpisodes: totalEpisodes,
  totalVolumes: totalVolumes,
  lastRemoteEpisode: lastRemoteEpisode,
  lastRemoteVolume: lastRemoteVolume,
  rating: rating,
);

BangumiBinding bindingForComic(String comicId) =>
    binding().copyWith(comicId: comicId);

class FakeBangumiGateway implements BangumiGateway {
  BangumiUser user = const BangumiUser('alice', 'Alice');
  List<BangumiSubject> searchResults = [];
  final searchResultsByKeyword = <String, List<BangumiSubject>>{};
  final Map<int, BangumiSubject> subjects = {};
  final Map<int, List<BangumiSubjectPerson>> persons = {};
  final Map<String, Completer<void>> searchBlockers = {};
  BangumiCollection? collection;
  Object? currentUserError;
  Completer<void>? currentUserBlocker;
  Completer<void>? subjectBlocker;
  Object? subjectError;
  Object? createError;
  Object? patchError;
  Object? getCollectionError;
  Completer<void>? getCollectionBlocker;
  var currentUserCalls = 0;
  final searchKeywords = <String>[];
  final subjectCalls = <int>[];
  final personCalls = <int>[];
  final operationCalls = <String>[];
  final collectionCalls = <(String, int)>[];
  final createFields = <(int, Map<String, dynamic>)>[];
  final patchFields = <Map<String, dynamic>>[];

  @override
  Future<BangumiUser> currentUser() async {
    currentUserCalls++;
    if (currentUserBlocker != null) await currentUserBlocker!.future;
    if (currentUserError != null) throw currentUserError!;
    return user;
  }

  @override
  Future<List<BangumiSubject>> searchSubjects(
    String keyword, {
    bool includeMagazines = false,
  }) async {
    searchKeywords.add(keyword);
    operationCalls.add('search:$keyword');
    await searchBlockers[keyword]?.future;
    return searchResultsByKeyword[keyword] ?? searchResults;
  }

  @override
  Future<BangumiSubject> getSubject(int subjectId) async {
    subjectCalls.add(subjectId);
    await subjectBlocker?.future;
    if (subjectError != null) throw subjectError!;
    return subjects[subjectId]!;
  }

  @override
  Future<List<BangumiSubjectPerson>> getSubjectPersons(int subjectId) async {
    personCalls.add(subjectId);
    return persons[subjectId] ?? const [];
  }

  @override
  Future<BangumiCollection?> getCollection(
    String username,
    int subjectId,
  ) async {
    collectionCalls.add((username, subjectId));
    operationCalls.add('collection:$subjectId');
    final blocker = getCollectionBlocker;
    if (blocker != null) {
      await blocker.future;
    }
    if (getCollectionError != null) throw getCollectionError!;
    return collection;
  }

  @override
  Future<void> createCollection(
    int subjectId,
    Map<String, dynamic> fields,
  ) async {
    createFields.add((subjectId, Map.of(fields)));
    if (createError != null) throw createError!;
    collection = BangumiCollection(
      type: fields['type'] as int,
      rate: 0,
      epStatus: fields['ep_status'] as int? ?? 0,
      volStatus: fields['vol_status'] as int? ?? 0,
    );
  }

  @override
  Future<void> patchCollection(
    int subjectId,
    Map<String, dynamic> fields,
  ) async {
    patchFields.add(Map.of(fields));
    if (patchError != null) throw patchError!;
    final current = collection!;
    collection = BangumiCollection(
      type: fields['type'] as int? ?? current.type,
      rate: fields['rate'] as int? ?? current.rate,
      epStatus: fields['ep_status'] as int? ?? current.epStatus,
      volStatus: fields['vol_status'] as int? ?? current.volStatus,
    );
  }
}

class RecordingTimer implements Timer {
  RecordingTimer(this.duration, this.callback);

  final Duration duration;
  final void Function() callback;
  var cancelled = false;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => 0;

  @override
  void cancel() {
    cancelled = true;
  }

  void fire() {
    if (!cancelled) {
      cancelled = true;
      callback();
    }
  }
}
