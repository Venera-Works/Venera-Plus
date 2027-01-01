import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_page_route.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

const _comic = Comic(
  'Entry fixture',
  '',
  'book',
  null,
  null,
  '',
  'eink-entry-fixture',
  null,
  null,
);

class _History extends Fake implements HistoryManager {
  @override
  History? find(String id, ComicType type) => null;
}

class _Source extends Fake implements ComicSource {
  _Source(this.metadata);

  final Future<Res<ComicDetails>> metadata;

  @override
  String get key => _comic.sourceKey;
  @override
  int get intKey => key.hashCode;
  @override
  String get filePath => '';
  @override
  LoadComicFunc get loadComicInfo =>
      (_) => metadata;
}

class _Routes extends NavigatorObserver {
  final routes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.add(route);
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    routes.remove(route);
  }
}

void main() {
  late Map<String, dynamic> previousSettings;
  late HistoryManager? previousHistory;
  late Completer<Res<ComicDetails>> metadata;

  setUp(() {
    previousSettings = jsonDecode(jsonEncode(appdata.toJson()['settings']));
    previousHistory = HistoryManager.cache;
    HistoryManager.cache = _History();
    appdata.settings['comicSpecificSettings'] = <String, dynamic>{};
    appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
    appdata.settings['deviceId'] = '';
    appdata.settings['eInkRefreshEnabled'] = false;
    metadata = Completer<Res<ComicDetails>>();
    ComicSourceManager().add(_Source(metadata.future));
  });

  tearDown(() {
    ComicSourceManager().remove(_comic.sourceKey);
    HistoryManager.cache = previousHistory;
    appdata.settings.replaceAll(previousSettings);
  });

  void setMode(String source, bool global, bool? device, bool comic) {
    appdata.settings['eInkRefreshEnabled'] = global;
    if (device != null) {
      appdata.settings.setEnabledDeviceSpecificSettings(true);
      appdata.settings.setDeviceReaderSetting('eInkRefreshEnabled', device);
    }
    appdata.settings.setEnabledComicSpecificSettings(_comic.id, source, true);
    appdata.settings.setReaderSetting(
      _comic.id,
      source,
      'eInkRefreshEnabled',
      comic,
    );
  }

  Future<_Routes> mount(WidgetTester tester, VoidCallback read) async {
    final observer = _Routes();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        navigatorObservers: [observer],
        home: Scaffold(
          body: TextButton(onPressed: read, child: const Text('Read')),
        ),
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      metadata.complete(const Res.error('offline'));
      await tester.pump(const Duration(seconds: 1));
    });
    await tester.pumpAndSettle();
    return observer;
  }

  for (final (name, globalInk, deviceInk, comicInk) in [
    ('global mode with comic mode off', true, null, false),
    ('device mode with comic mode off', false, true, false),
    ('comic mode only', false, null, true),
    ('device opt-out overrides global mode', true, false, false),
    ('ordinary mode', false, null, false),
  ]) {
    final noMotion = (deviceInk ?? globalInk) || comicInk;
    final duration = noMotion
        ? Duration.zero
        : const Duration(milliseconds: 300);

    testWidgets('online reader entry: $name', (tester) async {
      setMode(_comic.sourceKey, globalInk, deviceInk, comicInk);
      final observer = await mount(tester, () {
        unawaited(openComic(App.rootContext, _comic, read: true));
      });
      await tester.tap(find.text('Read'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final loading = find.byType(ReaderWithLoading);
      final route = ModalRoute.of(tester.element(loading))! as AppPageRoute;
      expect(route.transitionDuration, duration);
      final spinner = tester.widget<CircularProgressIndicator>(
        find.descendant(
          of: loading,
          matching: find.byType(CircularProgressIndicator),
        ),
      );
      expect(spinner.value, noMotion ? .5 : null);
      expect(
        appdata.settings.getReaderSetting(
          _comic.id,
          _comic.sourceKey,
          'eInkRefreshEnabled',
        ),
        comicInk,
      );
      App.rootNavigatorKey.currentState!.removeRoute(observer.routes.last);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('local reader entry: $name', (tester) async {
      setMode('local', globalInk, deviceInk, comicInk);
      final comic = LocalComic(
        id: _comic.id,
        title: _comic.title,
        subtitle: '',
        tags: const [],
        directory: 'book',
        chapters: null,
        cover: '',
        comicType: ComicType.local,
        downloadedChapters: const [],
        createdAt: DateTime(2026),
      );
      final observer = await mount(tester, comic.read);
      await tester.tap(find.text('Read'));
      final route = observer.routes.last as AppPageRoute;
      expect(route.transitionDuration, duration);
      expect(route.builder(App.rootContext), isA<Reader>());
      expect(
        appdata.settings.getReaderSetting(
          _comic.id,
          'local',
          'eInkRefreshEnabled',
        ),
        comicInk,
      );
      // Inspect the actual navigation entry without starting the local reader's
      // storage, image and progress services, which this predicate does not own.
      App.rootNavigatorKey.currentState!.removeRoute(route);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('loading follows a captured reduced-motion policy', (
    tester,
  ) async {
    setMode(_comic.sourceKey, false, null, false);
    final reduced = ValueNotifier(true);
    await tester.pumpWidget(
      MaterialApp(
        home: AnimationPolicy(
          listenable: reduced,
          animationsDisabled: () => reduced.value,
          child: ReaderWithLoading(id: _comic.id, sourceKey: _comic.sourceKey),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<CircularProgressIndicator>(
            find.byType(CircularProgressIndicator),
          )
          .value,
      .5,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    metadata.complete(const Res.error('offline'));
    await tester.pump();
    reduced.dispose();
    expect(tester.takeException(), isNull);
  });
}
