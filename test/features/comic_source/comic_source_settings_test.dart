import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/js_engine.dart';

class _FakeJSInvokable extends JSInvokable {
  _FakeJSInvokable(this.callback);

  final dynamic Function(List args) callback;

  int destroyCount = 0;

  @override
  dynamic invoke(List args, [dynamic thisVal]) {
    return callback(args);
  }

  @override
  void destroy() {
    destroyCount++;
  }
}

class _SettingsSource extends Fake implements ComicSource {
  _SettingsSource(this.entries);

  final Map<String, Object?> entries;

  @override
  String get key => 'settings_test';
  @override
  String get name => 'Test source';
  @override
  String get filePath => 'settings_test.js';
  @override
  String get version => '1.0.0';
  @override
  AccountConfig? get account => null;
  @override
  Map<String, Map<String, String>>? get translations => null;
  @override
  final Map<String, dynamic> data = {};

  @override
  Map<String, Map<String, dynamic>> getSettingsDynamic() =>
      entries.cast<String, Map<String, dynamic>>();
}

Future<void> _expandSettings(
  WidgetTester tester,
  Map<String, Object?> entries,
) async {
  final source = _SettingsSource(entries);
  ComicSourceManager().add(source);
  addTearDown(() => ComicSourceManager().remove(source.key));
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => OverlayWidget(child!),
      home: const Scaffold(
        body: CustomScrollView(slivers: [ComicSourcesSliverList()]),
      ),
    ),
  );
  await tester.tap(find.text(source.name));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('invalid settings do not hide later callbacks or switches', (
    tester,
  ) async {
    await _expandSettings(tester, {
      'before': {'type': 'switch', 'title': 'Before', 'default': false},
      'broken': 'not an object',
      'missing': <String, dynamic>{},
      'wrong': {'type': 12},
      'action': {'type': 'callback', 'title': 'Action', 'callback': (_) {}},
      'after': {'type': 'switch', 'title': 'After', 'default': true},
    });
    expect(find.text('Before'), findsOneWidget);
    expect(find.text('Action'), findsOneWidget);
    expect(find.text('After'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('bad callback fields are skipped before building the tile', (
    tester,
  ) async {
    await _expandSettings(tester, {
      'badTitle': {
        'type': 'callback',
        'title': 12,
        'buttonText': 'Invalid title',
        'callback': (_) {},
      },
      'badButton': {
        'type': 'callback',
        'title': 'Invalid button',
        'buttonText': 12,
        'callback': (_) {},
      },
      'missingCallback': {
        'type': 'callback',
        'title': 'Missing callback',
        'callback': null,
      },
      'valid': {'type': 'callback', 'title': 'Valid', 'callback': (_) {}},
      'after': {'type': 'switch', 'title': 'After', 'default': true},
    });
    expect(find.text('Invalid title'), findsNothing);
    expect(find.text('Invalid button'), findsNothing);
    expect(find.text('Missing callback'), findsNothing);
    expect(find.text('Valid'), findsOneWidget);
    expect(find.text('Click'), findsOneWidget);
    expect(find.text('After'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final asyncFailure in [false, true]) {
    testWidgets(
      'callback shows the error and can run again (async=$asyncFailure)',
      (tester) async {
        registerShowMessageHandler((context, message) {
          showToast(message: message, context: context);
        });
        addTearDown(() => registerShowMessageHandler((_, _) {}));
        var calls = 0;
        final pending = Completer<void>();
        final error = StateError('Callback failed');
        await _expandSettings(tester, {
          'action': {
            'type': 'callback',
            'title': 'Action',
            'buttonText': 'Start',
            'callback': (_) {
              calls++;
              if (calls > 1) return null;
              if (!asyncFailure) throw error;
              return pending.future;
            },
          },
        });
        await tester.tap(find.text('Start'));
        await tester.pump();
        if (asyncFailure) {
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          pending.completeError(error);
          await tester.pump();
        }
        await tester.pump();
        expect(find.text(error.toString()), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 3));
        await tester.tap(find.text('Start'));
        await tester.pump();
        expect(calls, 2);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a pending callback can finish after settings collapse', (
    tester,
  ) async {
    final pending = Completer<void>();
    var calls = 0;
    await _expandSettings(tester, {
      'action': {
        'type': 'callback',
        'title': 'Action',
        'buttonText': 'Start',
        'callback': (_) {
          calls++;
          return pending.future;
        },
      },
    });
    await tester.tap(find.text('Start'));
    await tester.pump();
    expect(calls, 1);
    await tester.tap(find.text('Test source'));
    await tester.pumpAndSettle();
    expect(find.text('Action'), findsNothing);
    pending.complete();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('normalize settings filters invalid keys and wraps callbacks', () {
    final callback = _FakeJSInvokable((args) => 'called:${args.single}');

    final settings = debugNormalizeComicSourceSettings({
      'reader': {'label': 'Reader', 'onTap': callback, 1: 'ignored'},
      2: {'label': 'ignored group'},
      'invalid': 'not a map',
    });

    expect(settings!.keys, ['reader']);
    expect(settings['reader']!.containsKey(1), isFalse);
    expect(settings['reader']!['label'], 'Reader');
    expect(settings['reader']!['onTap'], isA<JSAutoFreeFunction>());

    final onTap = settings['reader']!['onTap'] as JSAutoFreeFunction;
    expect(onTap(['ok']), 'called:ok');
    expect(callback.destroyCount, 0);
  });

  test('normalize settings returns null for non-map values', () {
    expect(debugNormalizeComicSourceSettings(null), isNull);
    expect(debugNormalizeComicSourceSettings('bad'), isNull);
  });

  test('normalize loading config accepts dynamically typed map', () {
    final config = debugNormalizeComicSourceLoadingConfig(<dynamic, dynamic>{
      'url': 'https://example.com/image.jpg',
      'headers': {'referer': 'https://example.com'},
    });

    expect(config, {
      'url': 'https://example.com/image.jpg',
      'headers': {'referer': 'https://example.com'},
    });
  });

  test('normalize loading config rejects invalid values', () {
    expect(debugNormalizeComicSourceLoadingConfig(null), isNull);
    expect(debugNormalizeComicSourceLoadingConfig('bad'), isNull);
    expect(
      debugNormalizeComicSourceLoadingConfig(<dynamic, dynamic>{1: 'bad-key'}),
      isNull,
    );
  });

  test('normalize string keyed map accepts dynamic map', () {
    final map = debugNormalizeComicSourceStringKeyedMap(<dynamic, dynamic>{
      'images': ['1.jpg', '2.jpg'],
      'next': 'page-2',
    });

    expect(map, {
      'images': ['1.jpg', '2.jpg'],
      'next': 'page-2',
    });
  });

  test('normalize string keyed map rejects invalid keys', () {
    expect(debugNormalizeComicSourceStringKeyedMap(null), isNull);
    expect(debugNormalizeComicSourceStringKeyedMap('bad'), isNull);
    expect(
      debugNormalizeComicSourceStringKeyedMap(<dynamic, dynamic>{1: 'bad'}),
      isNull,
    );
  });

  test('normalize string list rejects invalid entries', () {
    expect(debugNormalizeComicSourceStringList(['1.jpg', '2.jpg']), [
      '1.jpg',
      '2.jpg',
    ]);
    expect(debugNormalizeComicSourceStringList(null), isNull);
    expect(debugNormalizeComicSourceStringList('bad'), isNull);
    expect(debugNormalizeComicSourceStringList(['1.jpg', 2]), isNull);
  });

  test('normalize comic list accepts dynamic item maps', () {
    final comics = debugNormalizeComicSourceComicList([
      <dynamic, dynamic>{
        'title': 'Comic A',
        'cover': 'cover.jpg',
        'id': 'a',
        'tags': ['tag'],
      },
    ], 'source');

    expect(comics, hasLength(1));
    expect(comics!.single.title, 'Comic A');
    expect(comics.single.sourceKey, 'source');
    expect(comics.single.tags, ['tag']);
  });

  test('normalize comic list rejects invalid item maps', () {
    expect(debugNormalizeComicSourceComicList(null, 'source'), isNull);
    expect(debugNormalizeComicSourceComicList('bad', 'source'), isNull);
    expect(debugNormalizeComicSourceComicList(['bad'], 'source'), isNull);
    expect(
      debugNormalizeComicSourceComicList([
        <dynamic, dynamic>{1: 'bad'},
      ], 'source'),
      isNull,
    );
  });

  test('normalize comic details accepts nested dynamic maps', () {
    final details = debugNormalizeComicSourceComicDetails(
      <dynamic, dynamic>{
        'title': 'Detail',
        'cover': 'cover.jpg',
        'tags': <dynamic, dynamic>{
          'author': ['name'],
          'ignored': 'not-list',
        },
        'thumbnails': ['thumb-1.jpg'],
        'recommend': [
          <dynamic, dynamic>{
            'title': 'Comic A',
            'cover': 'cover-a.jpg',
            'id': 'a',
            'tags': ['tag'],
          },
        ],
        'comments': [
          <dynamic, dynamic>{
            'userName': 'reader',
            'content': 'nice',
            'id': 'comment-1',
          },
        ],
      },
      'source',
      'detail-id',
    );

    expect(details!['sourceKey'], 'source');
    expect(details['comicId'], 'detail-id');

    final comicDetails = ComicDetails.fromJson(details);
    expect(comicDetails.title, 'Detail');
    expect(comicDetails.tags, {
      'author': ['name'],
    });
    expect(comicDetails.thumbnails, ['thumb-1.jpg']);
    expect(comicDetails.recommend!.single.sourceKey, 'source');
    expect(comicDetails.comments!.single.id, 'comment-1');
  });

  test('comic details preserve external service identifiers', () {
    final details = ComicDetails.fromJson({
      'title': 'Detail',
      'cover': 'cover.jpg',
      'tags': <String, List<String>>{},
      'sourceKey': 'webdav_library',
      'comicId': 'book',
      'externalIds': {'bangumi': '42', 7: 'ignored-key', 'ignored-value': 9},
    });

    expect(details.externalIds, {'bangumi': '42'});
    expect(details.toJson()['externalIds'], {'bangumi': '42'});
  });

  test('normalize comic details rejects invalid nested data', () {
    expect(
      debugNormalizeComicSourceComicDetails('bad', 'source', 'detail-id'),
      isNull,
    );
    expect(
      debugNormalizeComicSourceComicDetails(
        {
          'title': 'Detail',
          'cover': 'cover.jpg',
          'tags': <dynamic, dynamic>{
            1: ['bad'],
          },
        },
        'source',
        'detail-id',
      ),
      isNull,
    );
    expect(
      debugNormalizeComicSourceComicDetails(
        {
          'title': 'Detail',
          'cover': 'cover.jpg',
          'tags': <dynamic, dynamic>{
            'author': ['name'],
          },
          'recommend': ['bad'],
        },
        'source',
        'detail-id',
      ),
      isNull,
    );
  });

  test('normalize comments result accepts dynamic comment maps', () {
    final result = debugNormalizeComicSourceCommentsResult(<dynamic, dynamic>{
      'comments': [
        <dynamic, dynamic>{
          'userName': 'reader',
          'content': 'nice',
          'id': 12,
          'time': 1000,
        },
      ],
      'maxPage': 2,
    });

    expect(result!.data['maxPage'], 2);
    expect(result.comments, hasLength(1));
    expect(result.comments.single.userName, 'reader');
    expect(result.comments.single.id, '12');
  });

  test(
    'normalize comments result accepts userId, replyToId, replyToUserName and handles null id',
    () {
      final result = debugNormalizeComicSourceCommentsResult(<dynamic, dynamic>{
        'comments': [
          <dynamic, dynamic>{
            'userName': 'alice',
            'content': 'nested comment',
            'userId': 'u-100',
            'replyToId': 88,
            'replyToUserName': 'bob',
            'id': null,
          },
          <dynamic, dynamic>{
            'userName': 'bob',
            'content': 'root comment',
            'userId': 200,
            'id': 'c-88',
          },
        ],
      });

      expect(result!.comments, hasLength(2));
      final first = result.comments[0];
      expect(first.userName, 'alice');
      expect(first.content, 'nested comment');
      expect(first.userId, 'u-100');
      expect(first.replyToId, '88');
      expect(first.replyToUserName, 'bob');
      expect(first.id, isNull);

      final second = result.comments[1];
      expect(second.userName, 'bob');
      expect(second.content, 'root comment');
      expect(second.userId, '200');
      expect(second.replyToId, isNull);
      expect(second.replyToUserName, isNull);
      expect(second.id, 'c-88');
    },
  );

  test('normalize comments result rejects invalid data', () {
    expect(debugNormalizeComicSourceCommentsResult(null), isNull);
    expect(
      debugNormalizeComicSourceCommentsResult(<dynamic, dynamic>{
        'comments': 'bad',
      }),
      isNull,
    );
    expect(
      debugNormalizeComicSourceCommentsResult(<dynamic, dynamic>{
        'comments': [
          <dynamic, dynamic>{1: 'bad-key'},
        ],
      }),
      isNull,
    );
  });

  test('normalize archive list accepts dynamic item maps', () {
    final archives = debugNormalizeComicSourceArchiveList([
      <dynamic, dynamic>{
        'title': 'Volume 1',
        'description': 'zip archive',
        'id': 'archive-1',
      },
    ]);

    expect(archives, hasLength(1));
    expect(archives!.single.title, 'Volume 1');
    expect(archives.single.description, 'zip archive');
    expect(archives.single.id, 'archive-1');
  });

  test('normalize archive list rejects invalid data', () {
    expect(debugNormalizeComicSourceArchiveList(null), isNull);
    expect(debugNormalizeComicSourceArchiveList('bad'), isNull);
    expect(
      debugNormalizeComicSourceArchiveList([
        <dynamic, dynamic>{1: 'bad-key'},
      ]),
      isNull,
    );
  });

  test('normalize archive download url requires string', () {
    expect(
      debugNormalizeComicSourceArchiveDownloadUrl('https://example.com/a.zip'),
      'https://example.com/a.zip',
    );
    expect(debugNormalizeComicSourceArchiveDownloadUrl(null), isNull);
    expect(debugNormalizeComicSourceArchiveDownloadUrl(1), isNull);
  });
}
