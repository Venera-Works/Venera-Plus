import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera_plus/features/local_comics/local_comics.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';

import '../../support/sqlite.dart';

void main() {
  test('重载跳过损坏云端原件记录并保留正常封面', () async {
    final root = await Directory.systemTemp.createTemp('local-cover-index-');
    addTearDown(() async {
      LocalManager.resetForTesting();
      await root.delete(recursive: true);
    });
    App.dataPath = root.path;
    LocalManager.resetForTesting();
    LocalManager.debugSkipComicSourceInit = true;
    await LocalManager().init();
    final directory = await Directory('${root.path}/book').create();
    final file = File('${directory.path}/cover.png');
    await file.writeAsBytes([1, 2, 3, 4]);
    for (final id in ['corrupt', 'healthy']) {
      await LocalManager().add(
        LocalComic(
          id: id,
          title: id,
          subtitle: '',
          tags: const [],
          directory: directory.path,
          chapters: null,
          cover: 'cover.png',
          comicType: ComicType.local,
          downloadedChapters: const [],
          createdAt: DateTime(2026),
        ),
      );
    }
    LocalManager.resetForTesting();
    final db = sqlite3.open('${root.path}/local.db');
    try {
      db.execute('UPDATE comics SET cloud_original = ? WHERE id = ?', [
        '{}',
        'corrupt',
      ]);
    } finally {
      db.close();
    }

    LocalManager.debugSkipComicSourceInit = true;
    final manager = LocalManager();
    await manager.init();
    expect(manager.findIndexedCover('corrupt', ComicType.local), isNull);
    final provider = manager.findIndexedCover('healthy', ComicType.local);
    expect(provider, isNotNull);
    final events = StreamController<ImageChunkEvent>.broadcast();
    addTearDown(events.close);
    expect(await provider!.load(events, () {}), [1, 2, 3, 4]);
  }, skip: !isSqliteAvailable());
}
