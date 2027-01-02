import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../remote_archive_comic.dart' show remoteArchiveImagePrefix;
import '../remote_comic_work.dart';
import '../remote_library_engine.dart';

/// 先在模拟结果中检查归属。网盘操作完成后重新读取用户记录，避免用预览时的旧进度覆盖新进度。
class OrganizationLinks {
  OrganizationLinks._(this.sourceKey, this._moves);

  final String sourceKey;
  final Map<String, String> _moves;
  final _sources = <({OrganizationBook book, OrganizationBook? target})>[];
  final _targets = <String, OrganizationBook>{};

  static List<String> _paths(OrganizationBook book) => [
    ?book.archive,
    for (final volume in book.volumes) volume.id,
    ...book.images,
  ];

  static Future<OrganizationLinks> prepare(
    String sourceKey,
    List<OrganizationBook> before,
    List<OrganizationBook> after,
    Map<String, String> moves, {
    Map<String, int> metadataSubjects = const {},
  }) async {
    final links = OrganizationLinks._(sourceKey, Map.unmodifiable(moves));
    final files = <String, List<OrganizationBook>>{};
    for (final book in after) {
      for (final path in _paths(book)) {
        (files[path] ??= []).add(book);
      }
    }
    // 一个源的全部正文必须恰好覆盖一个目标的全部正文。不能只依据同名目录、
    // 共同的 metadata.json 或其中一个分卷决定收藏和进度的新归属。
    for (final book in before) {
      final paths = _paths(book);
      final mapped = [for (final path in paths) moves[path] ?? path];
      final matches = <String, OrganizationBook>{};
      var exact = true;
      for (final path in mapped) {
        final owners = files[path] ?? const <OrganizationBook>[];
        if (owners.length != 1) exact = false;
        for (final owner in owners) {
          matches[owner.id] = owner;
        }
      }
      final target = exact && matches.length == 1
          ? matches.values.single
          : null;
      // 新元数据会被自动用于绑定。即使作品 ID 没有变化，也不能让它与用户绑定的条目冲突。
      final subjectId = metadataSubjects[target?.metadataPath];
      if (subjectId != null) {
        final binding = BangumiService().bindingFor(sourceKey, book.id);
        if (binding != null && binding.subjectId != subjectId) {
          links._conflict(
            book,
            'The Bangumi match conflicts with the current binding.'.tl,
          );
        }
      }
      if (target != null &&
          target.id == book.id &&
          listEquals(paths, _paths(target)) &&
          listEquals(paths, mapped)) {
        continue;
      }
      for (final entry in matches.entries) {
        if (entry.key != book.id) links._targets[entry.key] = entry.value;
      }
      final targetPaths = target == null ? null : _paths(target);
      links._sources.add((
        book: book,
        target:
            targetPaths != null &&
                mapped.length == targetPaths.length &&
                setEquals(mapped.toSet(), targetPaths.toSet())
            ? target
            : null,
      ));
    }
    await links._plan();
    return links;
  }

  Never _conflict(OrganizationBook book, String reason) {
    throw StateError(
      'Cancel the group containing “@book”. @reason'.tlParams({
        'book': book.title.isEmpty ? book.id : book.title,
        'reason': reason,
      }),
    );
  }

  Future<void> apply() async {
    final plan = await _plan();
    for (final step in plan) {
      step.write();
    }
    for (final step in plan) {
      await step.moveBinding?.call();
    }
  }

  Future<List<({void Function() write, Future<void> Function()? moveBinding})>>
  _plan() async {
    if (_sources.isEmpty && _targets.isEmpty) return [];
    final type = ComicType.fromKey(sourceKey);
    final histories = HistoryManager();
    final favorites = LocalFavoritesManager();
    final images = ImageFavoriteManager();
    final bangumi = BangumiService();
    final plan =
        <({void Function() write, Future<void> Function()? moveBinding})>[];
    for (final id in {
      ..._targets.keys,
      for (final source in _sources) source.book.id,
    }) {
      await histories.flushReadingProgress(id: id, type: type);
    }
    for (final target in _targets.values) {
      final id = target.id;
      final data = histories.relocationData(id, type);
      if (data.history != null ||
          data.hasStats ||
          images.find(id, sourceKey) != null ||
          favorites.isExist(id, type) ||
          favorites.hasUpdateState(id, type) ||
          bangumi.bindingFor(sourceKey, id) != null ||
          bangumi.hasPendingProgress(sourceKey, id)) {
        _conflict(target, 'The destination already has personal records.'.tl);
      }
    }
    for (final (:book, :target) in _sources) {
      final id = book.id;
      final data = histories.relocationData(id, type);
      final history = data.history;
      final pages = images.find(id, sourceKey)?.imageFavoritesEp;
      final favorite =
          favorites.hasUpdateState(id, type) || favorites.isExist(id, type);
      final binding = bangumi.bindingFor(sourceKey, id);
      if (bangumi.hasPendingProgress(sourceKey, id)) {
        _conflict(book, 'Bangumi progress is still pending.'.tl);
      }
      final personal =
          history != null || data.hasStats || pages != null || favorite;
      if (!personal && binding == null) continue;
      // Bangumi 绑定只关联整部作品。个人记录另需保证分组和章节位置完全可对应。
      if (target == null || personal && !_sameLayout(book, target)) {
        _conflict(
          book,
          'Personal records cannot be matched to the new chapter layout.'.tl,
        );
      }
      final nextId = target.id;
      final changed = id != nextId;
      final ids = <String, String>{
        for (final volume in book.volumes)
          volume.id: _moves[volume.id] ?? volume.id,
      };
      var state = favorites.getUpdateState(id, type);
      if (personal && ids.isNotEmpty) {
        try {
          _renameVolumes(book, target, history, pages);
          if (!state.isEmpty) state = state.renameChapters(ids);
        } on FormatException {
          _conflict(
            book,
            'Personal records cannot be matched to the new chapter layout.'.tl,
          );
        }
      }
      String cover(String value) {
        if (value.startsWith(remoteComicWorkImagePrefix) &&
            target.volumes.isNotEmpty) {
          final location = RemoteComicWork.location(nextId);
          return RemoteComicWork(
            directory: location.directory,
            family: location.family,
            title: target.title,
            volumes: target.volumes,
          ).imageKey(target.volumes.first);
        }
        if (value.startsWith(remoteArchiveImagePrefix) &&
            target.archive != null) {
          return RemoteArchiveComic(path: target.archive!, size: 0).imageKey();
        }
        return _moves[value] ?? value;
      }

      if (history != null) history.cover = cover(history.cover);
      if (pages != null) {
        for (final chapter in pages) {
          // 归档图片键含旧路径与版本，不能伪造新指纹。保留实际收藏的页码，
          // 下次显示时由 ImageFavoritesProvider 按新作品与章节重新解析图片键。
          chapter.imageFavorites = [
            for (final image in chapter.imageFavorites)
              image.copyWith(
                id: nextId,
                eid: chapter.eid,
                epName: chapter.epName,
                imageKey: book.images.isEmpty
                    ? ''
                    : _moves[image.imageKey] ?? image.imageKey,
              ),
          ];
        }
      }
      plan.add((
        write: () {
          if (history != null || pages != null || data.hasStats && changed) {
            histories.relocateComic(
              sourceKey: sourceKey,
              type: type,
              oldId: id,
              newId: nextId,
              history: history,
              pages: pages,
            );
          }
          if (favorite) favorites.relocateComic(id, type, nextId, cover, state);
        },
        moveBinding: binding == null || !changed
            ? null
            : () => bangumi.relocateBinding(binding, nextId),
      ));
    }
    return plan;
  }

  bool _sameLayout(OrganizationBook book, OrganizationBook target) {
    if (!listEquals([
      for (final path in _paths(book)) _moves[path] ?? path,
    ], _paths(target))) {
      return false;
    }
    if (book.archive != null) return target.archive != null;
    if (book.volumes.isNotEmpty) {
      if (book.volumes.length != target.volumes.length) return false;
      for (var i = 0; i < book.volumes.length; i++) {
        if (book.volumes[i].edition != target.volumes[i].edition) return false;
      }
      return true;
    }

    // 纯图片的子目录名就是章节 ID。只接受整本平移，确保元数据页段及相对顺序不变。
    if (book.images.isEmpty || book.images.length != target.images.length) {
      return false;
    }
    final root = book.metadataPath.substring(
      0,
      book.metadataPath.lastIndexOf('/') + 1,
    );
    final nextRoot = target.metadataPath.substring(
      0,
      target.metadataPath.lastIndexOf('/') + 1,
    );
    for (var i = 0; i < book.images.length; i++) {
      final path = book.images[i];
      if (!path.startsWith(root) ||
          '$nextRoot${path.substring(root.length)}' != target.images[i]) {
        return false;
      }
    }
    return true;
  }

  void _renameVolumes(
    OrganizationBook book,
    OrganizationBook target,
    History? history,
    List<ImageFavoritesEp>? pages,
  ) {
    ReadingCatalog catalog(OrganizationBook value) =>
        readingCatalogFromComicChapters(
          ComicChapters.fromJson(comicVolumeChapters(value.volumes)),
        )!;
    final before = catalog(book);
    final after = catalog(target);
    if (before.chapters.length != book.volumes.length ||
        after.chapters.length != target.volumes.length) {
      throw const FormatException('Duplicate volumes');
    }
    final titles = {
      for (final volume in target.volumes) volume.id: volume.title,
    };
    if (history != null) {
      final progress = history.readingProgress;
      if (progress?.catalog?.hasSameChapters(before) == false) {
        throw const FormatException('Stale reading catalog');
      }
      final episodes = <String>{
        for (final chapter in before.chapters)
          chapter.group == null
              ? chapter.ep.toString()
              : '${chapter.group}-${chapter.ep}',
      };
      if (!episodes.containsAll(history.readEpisode)) {
        throw const FormatException('Unknown read episode');
      }
      if (history.ep > 0) {
        final index = before.indexOf(
          ReadingPosition(
            ep: history.ep,
            group: history.group,
            page: history.page,
          ),
        );
        if (index == null) throw const FormatException('Unknown chapter');
        history.chapterTitle = titles[after.chapters[index].id];
      }
      history.readingProgress = progress?.renameChapters(before, after);
    }
    if (pages != null) {
      for (final chapter in pages) {
        final index = chapter.ep - 1;
        if (index < 0 ||
            index >= before.chapters.length ||
            before.chapters[index].id != chapter.eid) {
          throw const FormatException('Unknown saved page chapter');
        }
        chapter.eid = after.chapters[index].id;
        chapter.epName = titles[chapter.eid]!;
      }
    }
  }
}
