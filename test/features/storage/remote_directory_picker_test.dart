import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/storage/storage.dart';
import 'package:venera_plus/foundation/modern_theme.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

void main() {
  testWidgets('现代远程目录的路径与子目录居中对齐，窄屏仍能勾选和返回', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1680, 950);
    addTearDown(tester.view.reset);
    final store = _DirectoryStore();
    final result = await _openPicker(tester, store, modern: true);
    final current = tester.getRect(
      find.widgetWithText(ListTile, 'Current folder'),
    );
    final folder = tester.getRect(find.widgetWithText(ListTile, 'Comics'));
    expect(current.center.dx, closeTo(840, 1));
    expect(current.width, lessThanOrEqualTo(760));
    expect(folder.width, current.width);
    expect(folder.left, current.left);
    expect(folder.top, greaterThan(current.bottom));
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Comics'),
        matching: find.byIcon(Icons.arrow_right),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Comics'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(320, 800);
    await tester.pumpAndSettle();
    expect(find.text('/Comics/'), findsOneWidget);
    await tester.tap(_checkbox('Ongoing'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Parent directory'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result.future, ['/Comics/Ongoing/']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('checkboxes select across folders without navigating', (
    tester,
  ) async {
    final store = _DirectoryStore();
    RemoteFileStore? released;
    final result = await _openPicker(
      tester,
      store,
      initialDirectories: ['/Comics/Ongoing', '/Comics/Ongoing/'],
      disposeStore: true,
      onDisposeStore: (value) => released = value,
    );
    expect(find.text('notes.txt'), findsNothing);
    expect(find.text('1 folders selected'), findsOneWidget);
    await tester.tap(find.text('Comics'));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(_checkbox('Ongoing')).value, isTrue);

    final requests = List<String>.of(store.listed);
    await tester.tap(_checkbox('Completed'));
    await tester.pumpAndSettle();
    expect(store.listed, requests);
    expect(find.text('Current path: /Comics/'), findsOneWidget);
    expect(result.isCompleted, isFalse);

    await tester.tap(find.text('Empty'));
    await tester.pumpAndSettle();
    expect(find.text('No subfolders'), findsOneWidget);
    await tester.tap(_checkbox('Current folder'));
    await tester.pumpAndSettle();
    expect(find.text('3 folders selected'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Parent directory'),
        matching: find.byType(Checkbox),
      ),
      findsNothing,
    );

    await tester.tap(find.text('Parent directory'));
    await tester.pumpAndSettle();
    for (final name in ['Ongoing', 'Completed', 'Empty']) {
      expect(tester.widget<Checkbox>(_checkbox(name)).value, isTrue);
    }
    expect(result.isCompleted, isFalse);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result.future, [
      '/Comics/Ongoing/',
      '/Comics/Completed/',
      '/Comics/Empty/',
    ]);
    expect(store.cancelCount, 1);
    expect(released, same(store));
  });

  testWidgets('current root stays selectable when listing fails', (
    tester,
  ) async {
    final store = _DirectoryStore()..listingError = 'Unable to list folders';
    final result = await _openPicker(tester, store);
    expect(find.text('Unable to list folders'), findsOneWidget);
    expect(find.text('Root directory'), findsOneWidget);
    await tester.tap(_checkbox('Current folder'));
    await tester.pumpAndSettle();
    expect(find.text('1 folders selected'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result.future, ['/']);
  });

  testWidgets('multiple selections can be cleared explicitly', (tester) async {
    final store = _DirectoryStore();
    final result = await _openPicker(
      tester,
      store,
      initialDirectories: ['/Comics/'],
    );
    await tester.tap(_checkbox('Comics'));
    await tester.pumpAndSettle();
    expect(find.text('0 folders selected'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result.future, isEmpty);
  });

  testWidgets('going back discards changes and preserves initial directories', (
    tester,
  ) async {
    final initial = <String>['/Comics/'];
    final store = _DirectoryStore();
    final result = await _openPicker(
      tester,
      store,
      initialDirectories: initial,
    );
    await tester.tap(_checkbox('Backups'));
    await tester.pumpAndSettle();
    expect(find.text('2 folders selected'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await result.future, isNull);
    expect(initial, ['/Comics/']);
    expect(store.cancelCount, 0);
  });

  testWidgets('single selection replaces the target and waits for Done', (
    tester,
  ) async {
    final result = await _openPicker(
      tester,
      _DirectoryStore(),
      multiSelect: false,
      initialDirectories: ['/Comics/'],
    );
    await tester.tap(_checkbox('Backups'));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(_checkbox('Comics')).value, isFalse);
    expect(tester.widget<Checkbox>(_checkbox('Backups')).value, isTrue);
    expect(find.text('1 folders selected'), findsOneWidget);
    expect(result.isCompleted, isFalse);

    await tester.tap(_checkbox('Backups'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Done'))
          .onPressed,
      isNull,
    );
    await tester.tap(_checkbox('Current folder'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(await result.future, ['/']);
  });
}

Finder _checkbox(String title) => find.descendant(
  of: find.widgetWithText(ListTile, title),
  matching: find.byType(Checkbox),
);

Future<Completer<List<String>?>> _openPicker(
  WidgetTester tester,
  _DirectoryStore store, {
  List<String> initialDirectories = const [],
  bool multiSelect = true,
  bool disposeStore = false,
  void Function(RemoteFileStore)? onDisposeStore,
  double textScale = 1,
  bool modern = false,
}) async {
  final result = Completer<List<String>?>();
  await tester.pumpWidget(
    MaterialApp(
      theme: modern ? const ModernTheme().apply(ThemeData()) : null,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () async {
              result.complete(
                await Navigator.of(context).push<List<String>>(
                  MaterialPageRoute(
                    builder: (_) => RemoteDirectoryPicker(
                      store: store,
                      initialDirectories: initialDirectories,
                      multiSelect: multiSelect,
                      disposeStore: disposeStore,
                      onDisposeStore: onDisposeStore,
                    ),
                  ),
                ),
              );
            },
            child: const Text('Choose folders'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Choose folders'));
  await tester.pumpAndSettle();
  return result;
}

class _DirectoryStore extends Fake implements RemoteFileStore {
  final listed = <String>[];
  String? listingError;
  var cancelCount = 0;

  @override
  Future<List<RemoteEntry>> list(
    String directory, {
    bool refresh = false,
  }) async {
    listed.add(directory);
    if (listingError != null) throw RemoteStorageException(listingError!);
    return _directories[directory] ?? const [];
  }

  @override
  Future<void> cancelAll() async => cancelCount++;
}

const _directories = <String, List<RemoteEntry>>{
  '/': [
    RemoteEntry(name: 'Comics', path: '/Comics', isDirectory: true),
    RemoteEntry(name: 'Backups', path: '/Backups/', isDirectory: true),
    RemoteEntry(name: 'notes.txt', path: '/notes.txt', isDirectory: false),
  ],
  '/Comics/': [
    RemoteEntry(name: 'Ongoing', path: '/Comics/Ongoing/', isDirectory: true),
    RemoteEntry(
      name: 'Completed',
      path: '/Comics/Completed/',
      isDirectory: true,
    ),
    RemoteEntry(name: 'Empty', path: '/Comics/Empty/', isDirectory: true),
  ],
};
