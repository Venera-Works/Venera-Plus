import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart' as sql;
import 'package:uuid/uuid.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/local_comics/local_comic_metadata.dart';
import 'package:venera_plus/features/local_comics/local_comic_metadata_rules.dart';
import 'package:venera_plus/features/local_comics/local_comic_volume_work.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

import '../local_storage_guard.dart';
import 'document_import.dart';
import 'cbz.dart';
import 'epub_import.dart';
import 'pdf_import.dart';
import 'pdf_import_batch.dart';
import 'pdf_import_dialog.dart';
import 'pdf_import_tasks.dart';
import 'volume_import.dart';

class ImportComic {
  final String? selectedFolder;
  final bool copyToLocal;

  const ImportComic({this.selectedFolder, this.copyToLocal = true});

  Future<bool> cbz() => LocalComicStorageGuard.instance.runImport(() async {
    final selection = await selectNamedFile(ext: ['cbz', 'zip', '7z', 'cb7']);
    if (selection == null) return false;
    var controller = showLoadingDialog(App.rootContext, allowCancel: false);
    late final ({int importedCount, List<String> failures}) result;
    try {
      result = await CBZ.importArchive(
        await selection.prepare(),
        originalFileName: selection.name,
        discoverSidecars: selection.canAccessAdjacentFiles,
        registerComic: (comic) => registerComic(comic, folder: selectedFolder),
      );
    } catch (e, s) {
      Log.error("Import Comic", e.toString(), s);
      App.rootContext.showMessage(message: e.toString());
      return false;
    } finally {
      controller.close();
      await _releaseSelection(selection);
    }
    await _showArchiveImportResult(
      importedCount: result.importedCount,
      failures: result.failures,
    );
    return result.importedCount > 0;
  });

  Future<bool> multipleCbz() =>
      LocalComicStorageGuard.instance.runImport(() async {
        var picker = DirectoryPicker();
        var dir = await picker.pickDirectory();
        if (dir == null) {
          return false;
        }
        var files = (await dir.list(followLinks: false).toList())
            .whereType<File>()
            .toList();
        files.removeWhere((file) => !isComicArchiveFileName(file.name));
        files.sort((a, b) => compareComicFileNames(a.name, b.name));
        var controller = showLoadingDialog(App.rootContext, allowCancel: false);
        var importedCount = 0;
        final failures = <String>[];
        try {
          for (var file in files) {
            try {
              final result = await CBZ.importArchive(
                file,
                registerComic: (comic) =>
                    registerComic(comic, folder: selectedFolder),
                failurePrefix: file.name,
              );
              importedCount += result.importedCount;
              failures.addAll(result.failures);
            } catch (e, s) {
              Log.error("Import Comic", '${file.name}: $e', s);
              failures.add('${file.name}: $e');
            }
          }
        } finally {
          controller.close();
        }
        if (files.isEmpty) {
          App.rootContext.showMessage(message: "No valid comics found".tl);
          return false;
        }
        await _showArchiveImportResult(
          importedCount: importedCount,
          failures: failures,
        );
        return importedCount > 0;
      });

  Future<void> _showArchiveImportResult({
    required int importedCount,
    required List<String> failures,
  }) async {
    if (failures.isNotEmpty) {
      await showDialog<void>(
        context: App.rootContext,
        builder: (context) => AlertDialog(
          title: Text(
            'Success: @a, Failed: @b'.tlParams({
              'a': importedCount,
              'b': failures.length,
            }),
          ),
          content: SingleChildScrollView(
            child: SelectableText(failures.join('\n\n')),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text('Close'.tl),
            ),
          ],
        ),
      );
    } else if (importedCount > 0) {
      App.rootContext.showMessage(
        message: 'Imported @a comics'.tlParams({'a': importedCount}),
      );
    }
  }

  Future<bool> pdf() async {
    try {
      final selected = await selectFiles(
        ext: ['pdf'],
        uniformTypeIdentifiers: ['com.adobe.pdf'],
      );
      if (selected.isEmpty) return false;
      final task = PdfImportTasks.instance.add(
        files: selected,
        batch: PdfImportBatch.documents((
          selection,
          file,
          onProgress,
          cancellation,
        ) async {
          await PdfComicImporter.import(
            file,
            originalFileName: selection.name,
            discoverSidecars: selection.canAccessAdjacentFiles,
            onProgress: onProgress,
            cancellation: cancellation,
            registerComic: (comic) =>
                registerComic(comic, folder: selectedFolder),
          );
        }),
      );
      await showPdfImportDialog(context: App.rootContext, task: task);
      // Closing the view accepts the task. Its eventual completion must not
      // navigate away from whatever the user is reading in the meantime.
      return true;
    } catch (e, s) {
      Log.error('Import PDF', e.toString(), s);
      App.rootContext.showMessage(message: _documentImportError(e));
      return false;
    }
  }

  Future<bool> epub() => LocalComicStorageGuard.instance.runImport(() async {
    final selected = await selectNamedFile(ext: ['epub']);
    if (selected == null) return false;
    final controller = showLoadingDialog(
      App.rootContext,
      allowCancel: false,
      withProgress: true,
      message: 'Importing EPUB'.tl,
    );
    try {
      await EpubComicImporter.import(
        await selected.prepare(),
        originalFileName: selected.name,
        discoverSidecars: selected.canAccessAdjacentFiles,
        registerComic: (comic) => registerComic(comic, folder: selectedFolder),
        onProgress: (current, total) {
          if (total <= 0 || current < total) {
            controller
              ..setProgress(total <= 0 ? null : current / total)
              ..setMessage(
                'Copying EPUB (@current/@total)'.tlParams({
                  'current': bytesToReadableString(current),
                  'total': total <= 0 ? '—' : bytesToReadableString(total),
                }),
              );
          } else {
            controller
              ..setProgress(1)
              ..setMessage('Importing EPUB'.tl);
          }
        },
      );
    } catch (e, s) {
      Log.error('Import EPUB', e.toString(), s);
      App.rootContext.showMessage(message: _documentImportError(e));
      return false;
    } finally {
      controller.close();
      await _releaseSelection(selected);
    }
    App.rootContext.showMessage(
      message: 'Imported @a comics'.tlParams({'a': 1}),
    );
    return true;
  });

  static Future<void> _releaseSelection(FileSelection selection) async {
    try {
      await selection.dispose();
    } catch (error, stack) {
      Log.error('Import Comic cleanup', error, stack);
    }
  }

  static String _documentImportError(Object error) {
    final message = error is FormatException
        ? error.message.toString()
        : error.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
    return message.tl;
  }

  Future<bool> ehViewer() => LocalComicStorageGuard.instance.runImport(
    () async {
      final selected = await selectNamedFile(ext: ['db']);
      if (selected == null) return false;
      final imported = <String?, List<LocalComic>>{};
      final cancellation = DocumentImportCancellation();
      LoadingDialogController? controller;
      try {
        final comicSrc = await DirectoryPicker().pickDirectory();
        if (comicSrc == null) return false;
        controller = showLoadingDialog(
          App.rootContext,
          onCancel: cancellation.cancel,
        );
        final dbFile = await selected.prepare();
        cancellation.throwIfCancelled();

        Future<List<LocalComic>> validateComics(List<sql.Row> comics) async {
          List<LocalComic> imported = [];
          for (var comic in comics) {
            cancellation.throwIfCancelled();
            var comicDir = Directory(
              FilePath.join(comicSrc.path, comic['DIRNAME'] as String),
            );
            String titleJP = comic['TITLE_JPN'] == null
                ? ""
                : comic['TITLE_JPN'] as String;
            String title = titleJP == "" ? comic['TITLE'] as String : titleJP;
            int timeStamp = comic['TIME'] as int;
            DateTime downloadTime = timeStamp != 0
                ? DateTime.fromMillisecondsSinceEpoch(timeStamp)
                : DateTime.now();
            var comicObj = await _checkSingleComic(
              comicDir,
              title: title,
              tags: [
                //1 >> x
                [
                  "MISC",
                  "DOUJINSHI",
                  "MANGA",
                  "ARTISTCG",
                  "GAMECG",
                  "IMAGE SET",
                  "COSPLAY",
                  "ASIAN PORN",
                  "NON-H",
                  "WESTERN",
                ][(log(comic['CATEGORY'] as int) / ln2).floor()],
              ],
              createTime: downloadTime,
            );
            if (comicObj == null) {
              continue;
            }
            imported.add(comicObj);
          }
          return imported;
        }

        final db = sql.sqlite3.open(dbFile.path, mode: sql.OpenMode.readOnly);
        try {
          final tags = <String>{
            '',
            for (final row in db.select(
              'SELECT LABEL FROM DOWNLOAD_LABELS ORDER BY TIME DESC',
            ))
              row['LABEL'] as String,
          };
          for (final tag in tags) {
            cancellation.throwIfCancelled();
            final folderName = tag.isEmpty
                ? '(EhViewer)Default'.tl
                : '(EhViewer)$tag';
            final comicList = db.select(
              '''
                SELECT *
                FROM DOWNLOAD_DIRNAME DN
                LEFT JOIN DOWNLOADS DL ON DL.GID = DN.GID
                WHERE DL.LABEL IS ? AND DL.STATE = 3
                ORDER BY DL.TIME DESC
                ''',
              [tag.isEmpty ? null : tag],
            );
            final validComics = await validateComics(comicList);
            if (validComics.isNotEmpty) {
              (imported[folderName] ??= []).addAll(validComics);
            }
          }
        } finally {
          db.close();
        }
      } on DocumentImportCancelled {
        return false;
      } catch (e, s) {
        Log.error("Import Comic", e.toString(), s);
        App.rootContext.showMessage(message: e.toString());
        return false;
      } finally {
        await _releaseSelection(selected);
        controller?.close();
      }
      if (cancellation.isCancelled) return false;
      return registerComics(imported, copyToLocal, createMissingFolders: true);
    },
  );

  Future<bool> directory(
    bool single,
  ) => LocalComicStorageGuard.instance.runImport(() async {
    final picker = DirectoryPicker();
    final directory = await picker.pickDirectory();
    if (directory == null) return false;
    final images = <LocalComic>[];
    final works = <LocalComicVolumeWork>[];
    final originals = <File>[];
    final failures = <String>[];
    var importedDocuments = 0;
    final cancellation = DocumentImportCancellation();
    final controller = showLoadingDialog(
      App.rootContext,
      barrierDismissible: false,
      closeOnCancel: false,
      onCancel: cancellation.cancel,
    );

    void recordFailure(String name, Object error, StackTrace stack) {
      Log.error('Import Comic', '$name: $error', stack);
      failures.add('$name: ${_documentImportError(error)}');
    }

    Future<void> register(LocalComic comic) =>
        registerComic(comic, folder: selectedFolder);

    try {
      final entries = await _visibleEntries(directory);
      final detected = await LocalComicVolumeWork.discover(
        directory,
        libraryRoot: !single,
      );
      cancellation.throwIfCancelled();
      final members = _volumeMemberPaths(detected);
      if (single) {
        final layout = detected.any((work) => work.family == null)
            ? null
            : await ComicFileSystemLayout.inspectAsync(directory);
        final hasImages = layout?.hasImages == true;
        final files = entries.whereType<File>().where(_isImportableOriginal);
        final standalone = detected.isEmpty && !hasImages && files.length == 1
            ? files.single
            : null;
        if (standalone != null) {
          members.add(path.canonicalize(standalone.path));
        }
        if (detected.length > 1 ||
            (detected.isNotEmpty && hasImages) ||
            !await _unassignedOriginals(
              entries,
              members,
              cancellation,
              recursive: true,
            ).isEmpty) {
          throw const FormatException(
            'This directory contains multiple comics or ungrouped files. Select one comic directory or use Multiple Comics.',
          );
        }
        if (detected.isNotEmpty) {
          works.add(detected.single);
        } else if (standalone != null) {
          originals.add(standalone);
        } else if (hasImages) {
          final comic = await _checkSingleComic(directory, layout: layout);
          if (comic != null) images.add(comic);
        }
        if (works.isEmpty && originals.isEmpty && images.isEmpty) {
          App.rootContext.showMessage(message: "Invalid Comic".tl);
          return false;
        }
      } else {
        works.addAll(detected);
        final memberDirectories = {
          for (final member in members) path.dirname(member),
        };
        originals.addAll(
          await _unassignedOriginals(entries, members, cancellation).toList(),
        );
        for (final child in entries.whereType<Directory>()) {
          cancellation.throwIfCancelled();
          try {
            // 根作品里的版本目录已经归组，只检查尚未消费的文件。
            final childWorks =
                memberDirectories.contains(path.canonicalize(child.path))
                ? const <LocalComicVolumeWork>[]
                : await LocalComicVolumeWork.discover(child);
            works.addAll(childWorks);
            members.addAll(_volumeMemberPaths(childWorks));
            final childFiles = await _unassignedOriginals(
              await _visibleEntries(child),
              members,
              cancellation,
              recursive: true,
            ).toList();
            if (childWorks.every((work) => work.family != null)) {
              final layout = await ComicFileSystemLayout.inspectAsync(child);
              if (layout.hasImages) {
                final comic = await _checkSingleComic(child, layout: layout);
                if (comic != null) images.add(comic);
              }
            }
            originals.addAll(childFiles);
          } on DocumentImportCancelled {
            rethrow;
          } catch (error, stack) {
            recordFailure(child.name, error, stack);
          }
        }
      }
      for (final work in works) {
        cancellation.throwIfCancelled();
        try {
          await VolumeImport.copyAndRegister(
            work,
            cancellation: cancellation,
            registerComic: register,
          );
          importedDocuments++;
        } on DocumentImportCancelled {
          rethrow;
        } catch (error, stack) {
          recordFailure(work.title, error, stack);
        }
      }
      originals.sort((a, b) => compareComicFileNames(a.name, b.name));
      for (final file in originals) {
        cancellation.throwIfCancelled();
        try {
          final extension = comicFileExtension(file.name);
          if (isComicArchiveFileName(file.name)) {
            final result = await CBZ.importArchive(
              file,
              registerComic: register,
              failurePrefix: file.name,
            );
            importedDocuments += result.importedCount;
            failures.addAll(result.failures);
          } else {
            if (extension == 'pdf') {
              await PdfComicImporter.import(
                file,
                cancellation: cancellation,
                registerComic: register,
              );
            } else {
              await EpubComicImporter.import(file, registerComic: register);
            }
            importedDocuments++;
          }
        } on DocumentImportCancelled {
          rethrow;
        } catch (error, stack) {
          recordFailure(file.name, error, stack);
        }
      }
    } on DocumentImportCancelled {
      // 已完成登记的作品继续保留。
    } catch (error, stack) {
      Log.error('Import Comic', error, stack);
      App.rootContext.showMessage(message: _documentImportError(error));
      return false;
    } finally {
      controller.close();
    }
    if (importedDocuments > 0 || failures.isNotEmpty) {
      await _showArchiveImportResult(
        importedCount: importedDocuments,
        failures: failures,
      );
    }
    if (cancellation.isCancelled) return importedDocuments > 0;
    final registeredImages = await registerComics({
      selectedFolder: images,
    }, copyToLocal);
    return registeredImages || importedDocuments > 0;
  });

  static bool _isImportableOriginal(File file) =>
      isComicArchiveFileName(file.name) ||
      const {'epub', 'pdf'}.contains(comicFileExtension(file.name));

  static Future<List<FileSystemEntity>> _visibleEntries(
    Directory directory, [
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  ]) async {
    final entries = readEntries == null
        ? directory.list(followLinks: false)
        : Stream.fromIterable(await readEntries(directory));
    return entries
        .where((entry) => !isIgnoredComicStorageEntry(entry.name))
        .toList();
  }

  static Set<String> _volumeMemberPaths(Iterable<LocalComicVolumeWork> works) =>
      {
        for (final work in works)
          for (final id in work.chapters.ids)
            path.canonicalize(localComicVolumeFile(work.root, id).path),
      };

  static Stream<File> _unassignedOriginals(
    List<FileSystemEntity> entries,
    Set<String> members,
    DocumentImportCancellation cancellation, {
    bool recursive = false,
    Future<List<FileSystemEntity>> Function(Directory)? readEntries,
  }) async* {
    for (final entry in entries) {
      cancellation.throwIfCancelled();
      if (entry is File &&
          _isImportableOriginal(entry) &&
          !members.contains(path.canonicalize(entry.path))) {
        yield entry;
      } else if (recursive && entry is Directory) {
        yield* _unassignedOriginals(
          await _visibleEntries(entry, readEntries),
          members,
          cancellation,
          recursive: true,
          readEntries: readEntries,
        );
      }
    }
  }

  Future<bool> localDownloads() async {
    try {
      return await LocalComicStorageGuard.instance.runExclusive(
        _scanLocalDownloads,
      );
    } on LocalComicStorageBusy catch (error) {
      App.rootContext.showMessage(message: error.message.tl);
      return false;
    }
  }

  Future<bool> _scanLocalDownloads() async {
    final manager = LocalManager();
    final localDir = manager.directory;
    final registeredDirectories = {
      for (final comic in manager.getComics(LocalSortType.name))
        path.canonicalize(comic.baseDir),
    };
    // 保留任务引用，扫描期间仍可识别刚分配目录或进入取消清理的任务。
    final downloads = manager.downloadsWithUnfinishedOutput.toList();
    final cancelledOutputs = manager.cancelledDownloadOutputs.toList();
    bool isDownloadOutput(String directory) =>
        cancelledOutputs.any((output) => path.equals(output, directory)) ||
        downloads.any((task) {
          final output = task.path;
          return output != null && path.equals(output, directory);
        });

    final restored = <LocalComic>[];
    final cancellation = DocumentImportCancellation();
    final controller = showLoadingDialog(
      App.rootContext,
      onCancel: cancellation.cancel,
    );
    try {
      if (!await localDir.exists()) {
        App.rootContext.showMessage(message: "Local path not found".tl);
        return false;
      }
      await for (final entry in localDir.list(followLinks: false)) {
        cancellation.throwIfCancelled();
        if (entry is! Directory ||
            isIgnoredComicStorageEntry(entry.name) ||
            isDownloadOutput(entry.path) ||
            registeredDirectories.contains(path.canonicalize(entry.path))) {
          continue;
        }
        try {
          final stat = await entry.stat();
          // 各候选目录单独保留快照，继续扫描下一本时即可释放。
          final snapshot = <String, List<FileSystemEntity>>{};
          Future<List<FileSystemEntity>> readEntries(
            Directory directory,
          ) async {
            cancellation.throwIfCancelled();
            return snapshot[directory.path] ??= await directory
                .list(followLinks: false)
                .toList();
          }

          final works = await LocalComicVolumeWork.discover(
            entry,
            readEntries: readEntries,
          );
          final LocalComic? comic;
          if (works.isNotEmpty) {
            if (works.length != 1 ||
                works.single.family != null ||
                !await _unassignedOriginals(
                  await _visibleEntries(entry, readEntries),
                  _volumeMemberPaths(works),
                  cancellation,
                  recursive: true,
                  readEntries: readEntries,
                ).isEmpty) {
              continue;
            }
            comic = await VolumeImport.read(
              works.single,
              cancellation: cancellation,
              createdAt: stat.modified,
              id: '0',
              readEntries: readEntries,
            );
          } else {
            final layout = await ComicFileSystemLayout.inspectAsync(
              entry,
              readEntries: readEntries,
            );
            if (layout.hasImages) {
              comic = await _checkSingleComic(
                entry,
                layout: layout,
                createTime: stat.modified,
                useRelativePath: true,
                // 恢复候选统一在登记前判重。
                registeredNames: const {},
              );
            } else {
              final originals = (await _visibleEntries(
                entry,
                readEntries,
              )).whereType<File>().where(_isImportableOriginal).toList();
              if (originals.length != 1 ||
                  const {
                    '7z',
                    'cb7',
                  }.contains(comicFileExtension(originals.single.name))) {
                continue;
              }
              comic = await DocumentImportSession.readOriginal(
                originals.single,
                createdAt: stat.modified,
                siblings: (await readEntries(entry)).whereType<File>(),
                id: '0',
              );
            }
          }
          cancellation.throwIfCancelled();
          if (comic != null && !isDownloadOutput(entry.path)) {
            restored.add(comic);
          }
        } on DocumentImportCancelled {
          rethrow;
        } catch (error, stack) {
          Log.error('Import Comic', '${entry.name}: $error', stack);
        }
      }
      cancellation.throwIfCancelled();
      if (restored.isEmpty) {
        App.rootContext.showMessage(message: "No valid comics found".tl);
        return false;
      }
    } on DocumentImportCancelled {
      return false;
    } catch (e, s) {
      Log.error("Import Comic", e.toString(), s);
      App.rootContext.showMessage(message: e.toString());
    } finally {
      controller.close();
    }
    if (restored.any((comic) => comic.originalFileName == null)) {
      // 先检查最新书库，再按扫描顺序让分卷与已保留项判重。
      final registeredNames = <String>{};
      for (final comic in manager.getComics(LocalSortType.name)) {
        registeredNames.add(comic.title);
        registeredNames.add(comic.directory);
      }
      final keptTitles = <String>{};
      restored.removeWhere((comic) {
        if (comic.originalFileName == null &&
            (registeredNames.contains(comic.title) ||
                registeredNames.contains(comic.directory))) {
          return true;
        }
        if (comic.isVolumeWork && keptTitles.contains(comic.title)) {
          return true;
        }
        keptTitles.add(comic.title);
        return false;
      });
      if (restored.isEmpty) {
        App.rootContext.showMessage(message: "No valid comics found".tl);
        return false;
      }
    }
    return registerComics({null: restored}, false);
  }

  //Automatically search for cover image and chapters
  Future<LocalComic?> _checkSingleComic(
    Directory directory, {
    ComicFileSystemLayout? layout,
    String? id,
    String? title,
    String? subtitle,
    List<String>? tags,
    DateTime? createTime,
    bool useRelativePath = false,
    Set<String>? registeredNames,
  }) async {
    if (!(await directory.exists())) return null;
    var name = title ?? directory.name;
    layout ??= await ComicFileSystemLayout.inspectAsync(directory);
    if (layout.nestedDirectories.isNotEmpty) {
      final nested = layout.nestedDirectories.first;
      Log.info(
        "Import Comic",
        "Invalid Chapter: ${nested.parent.name}\nA directory is found in the chapter directory.",
      );
      return null;
    }
    final cover = layout.inferredCover;
    if (!layout.hasImages || cover == null) {
      Log.info("Import Comic", "Invalid Comic: $name\nNo cover image found.");
      return null;
    }
    final coverPath = layout.relativePath(cover);
    var directoryPath = useRelativePath ? directory.name : directory.path;
    final fallback = ComicMetaData(
      title: name,
      author: subtitle ?? '',
      tags: const [],
    );
    ComicMetaData metadata = fallback;
    final metadataFile = directory.joinFile('metadata.json');
    try {
      if (await metadataFile.exists()) {
        metadata = mergeLocalComicMetadata(
          fallback,
          decodeLocalComicMetadata(await metadataFile.readAsString()),
          pageCount: layout.useChapterDirectories
              ? null
              : layout.rootPages.length,
        );
      }
    } catch (error) {
      Log.warning('Import Comic', '读取目录元数据失败：$error');
    }
    name = title ?? metadata.title.trim();
    bool nameExists(String name) =>
        registeredNames?.contains(name) ??
        LocalManager().findByName(name) != null;
    if (nameExists(name) || (useRelativePath && nameExists(directory.name))) {
      Log.info("Import Comic", "Comic already exists: $name");
      return null;
    }
    ComicChapters? catalog;
    final pageCounts = <String, int>{};
    if (layout.useChapterDirectories) {
      for (final chapter in layout.chapters) {
        pageCounts[chapter.title] = chapter.pages.length;
      }
      catalog = await LocalComicMetadata.readDownloadedChapters(
        directory,
        pageCounts.keys,
      );
    } else if (metadata.chapters case final chapters?
        when chapters.isNotEmpty) {
      final chapterTitles = <String, String>{};
      for (final (index, chapter) in chapters.indexed) {
        final id = '$localComicRangeChapterPrefix$index';
        chapterTitles[id] = chapter.title;
        pageCounts[id] = chapter.end - chapter.start + 1;
      }
      catalog = ComicChapters(chapterTitles);
    } else {
      pageCounts[''] = layout.rootPages.length;
    }
    return LocalComic(
      id: id ?? '0',
      title: name,
      subtitle: subtitle == null || subtitle.isEmpty
          ? metadata.author
          : subtitle,
      tags: {...?tags, ...metadata.tags}.toList(),
      directory: directoryPath,
      chapters: catalog,
      cover: coverPath,
      comicType: ComicType.local,
      downloadedChapters: catalog?.ids.toList() ?? const [],
      createdAt: createTime != null && createTime.millisecondsSinceEpoch > 0
          ? createTime
          : DateTime.now(),
      description: metadata.description,
      bangumiSubjectId: metadata.bangumiSubjectId,
      chapterPageCounts: pageCounts,
    );
  }

  static Map<String, String> _reserveCopyDirectories(
    List<String> sources,
    String destination,
  ) {
    final targets = <String, String>{};
    try {
      for (final source in sources) {
        if (targets.containsKey(source)) continue;
        if (path.equals(source, destination) ||
            path.isWithin(source, destination)) {
          throw const FormatException('Cannot copy a directory into itself');
        }
        targets[source] = DocumentImportSession.allocateDirectory(
          destination,
          Directory(source).name,
        ).path;
      }
      return targets;
    } catch (_) {
      for (final target in targets.values) {
        Directory(target).deleteIfExistsSync(recursive: true);
      }
      rethrow;
    }
  }

  static Future<Map<String, String>> _copyDirectories(
    Map<String, dynamic> data,
  ) async {
    return overrideIO(() async {
      final targets = data['targets'] as Map<String, String>;
      Map<String, String> result = {};
      for (final entry in targets.entries) {
        var source = Directory(entry.key);
        var dest = Directory(entry.value);
        try {
          await copyDirectory(
            source,
            dest,
            requireNonEmpty: (file) => isComicImageFileName(file.name),
          );
        } catch (error, stack) {
          dest.deleteIfExistsSync(recursive: true);
          Log.error(
            'Import Comic',
            'Failed to copy ${source.path}: $error',
            stack,
          );
          continue;
        }
        result[source.path] = dest.path;
      }
      return result;
    });
  }

  @visibleForTesting
  static Future<Map<String, String>> debugCopyDirectories(
    List<String> directories,
    String destination,
  ) => _copyDirectories({
    'targets': _reserveCopyDirectories(directories, destination),
  });

  Future<Map<String?, List<LocalComic>>> _copyComicsToLocalDir(
    Map<String?, List<LocalComic>> comics,
    Set<String> ownedDirectories,
  ) async {
    var destPath = LocalManager().path;
    Map<String?, List<LocalComic>> result = {};
    for (var favoriteFolder in comics.keys) {
      result[favoriteFolder] = comics[favoriteFolder]!
          .where(
            (c) =>
                path.equals(c.directory, destPath) ||
                path.isWithin(destPath, c.directory),
          )
          .toList();
      comics[favoriteFolder]!.removeWhere(
        (c) =>
            path.equals(c.directory, destPath) ||
            path.isWithin(destPath, c.directory),
      );

      if (comics[favoriteFolder]!.isEmpty) {
        continue;
      }

      try {
        final targets = _reserveCopyDirectories(
          comics[favoriteFolder]!.map((e) => e.directory).toList(),
          destPath,
        );
        ownedDirectories.addAll(targets.values);
        var pathMap = await compute<Map<String, dynamic>, Map<String, String>>(
          _copyDirectories,
          {'targets': targets},
        );
        //Construct a new object since LocalComic.directory is a final String
        for (var c in comics[favoriteFolder]!) {
          if (!pathMap.containsKey(c.directory)) {
            App.rootContext.showMessage(message: 'Failed to copy comics'.tl);
            continue;
          }
          result[favoriteFolder]!.add(
            LocalComic(
              id: c.id,
              title: c.title,
              subtitle: c.subtitle,
              tags: c.tags,
              directory: pathMap[c.directory]!,
              chapters: c.chapters,
              cover: c.cover,
              comicType: c.comicType,
              downloadedChapters: c.downloadedChapters,
              createdAt: c.createdAt,
              originalFileName: c.originalFileName,
              description: c.description,
              bangumiSubjectId: c.bangumiSubjectId,
              chapterPageCounts: c.chapterPageCounts,
            ),
          );
        }
      } catch (e, s) {
        App.rootContext.showMessage(message: "Failed to copy comics".tl);
        Log.error("Import Comic", e.toString(), s);
        return result;
      }
    }
    return result;
  }

  Future<bool> registerComics(
    Map<String?, List<LocalComic>> importedComics,
    bool copy, {
    bool createMissingFolders = false,
  }) async {
    if (importedComics.values.every((comics) => comics.isEmpty)) return false;
    final ownedDirectories = <String>{};
    try {
      if (copy) {
        importedComics = await _copyComicsToLocalDir(
          importedComics,
          ownedDirectories,
        );
      }
      int importedCount = 0;
      final allocatedIds = <ComicType, BigInt>{};
      for (final entry in importedComics.entries) {
        final folder = entry.key;
        if (entry.value.isEmpty) continue;
        String? createdFolderId;
        if (createMissingFolders && folder != null) {
          final favorites = LocalFavoritesManager();
          if (!favorites.existsFolder(folder)) {
            createdFolderId = const Uuid().v4();
            favorites.createFolder(folder, false, createdFolderId);
          }
        }
        try {
          for (final comic in entry.value) {
            await _registerComic(comic, folder, allocatedIds);
            createdFolderId = null;
            ownedDirectories.remove(comic.directory);
            importedCount++;
          }
        } catch (_) {
          // 仅回退首本登记失败时本次新建的空分类，保留同名替换和其他写入。
          if (createdFolderId != null && folder != null) {
            final favorites = LocalFavoritesManager();
            if (favorites.getFolderId(folder) == createdFolderId &&
                favorites.count(folder) == 0) {
              favorites.deleteFolder(folder);
            }
          }
          rethrow;
        }
      }
      if (importedCount == 0) return false;
      App.rootContext.showMessage(
        message: "Imported @a comics".tlParams({'a': importedCount}),
      );
    } catch (e, s) {
      App.rootContext.showMessage(message: "Failed to register comics".tl);
      Log.error("Import Comic", e.toString(), s);
      return false;
    } finally {
      for (final directory in ownedDirectories) {
        await Directory(directory).deleteIgnoreError(recursive: true);
      }
    }
    return true;
  }

  Future<void> registerComic(LocalComic comic, {String? folder}) =>
      _registerComic(comic, folder, null);

  Future<void> _registerComic(
    LocalComic comic,
    String? folder,
    Map<ComicType, BigInt>? allocatedIds,
  ) async {
    final manager = LocalManager();
    final singleId = allocatedIds == null
        ? manager.findValidId(comic.comicType)
        : null;
    final favorites = folder == null ? null : LocalFavoritesManager();
    if (folder != null && !favorites!.existsFolder(folder)) {
      throw const FormatException('Favorite folder no longer exists');
    }
    final String id;
    if (allocatedIds == null) {
      id = singleId!;
      await manager.add(comic, id);
    } else {
      id = manager.addBatchImportedComic(comic, allocatedIds);
    }
    var addingFavorite = false;
    final favoriteGeneration = favorites?.generation;
    try {
      if (folder != null) {
        addingFavorite = true;
        final added = favorites!.addComic(
          folder,
          FavoriteItem(
            id: id,
            name: comic.title,
            coverPath: comic.cover,
            author: comic.subtitle,
            type: comic.comicType,
            tags: comic.tags,
            favoriteTime: comic.createdAt,
          ),
        );
        if (!added) {
          addingFavorite = false;
          throw const FormatException(
            'Comic already exists in this favorite folder',
          );
        }
      }
    } catch (_) {
      manager.remove(id, comic.comicType);
      // 批量分配后可能恰逢其他连接写入同名收藏，不能回滚别人的记录。
      if (addingFavorite &&
          folder != null &&
          (allocatedIds == null ||
              favorites!.generation != favoriteGeneration) &&
          favorites!.find(id, comic.comicType).contains(folder)) {
        favorites.deleteComicWithId(folder, id, comic.comicType);
      }
      rethrow;
    }
    if (comic.comicType == ComicType.local) {
      Future<void> refresh() async {
        try {
          final saved = manager.find(id, comic.comicType);
          if (saved != null) await LocalComicMetadata.refresh(saved);
        } catch (error, stack) {
          Log.error('Local comic metadata', error, stack);
        }
      }

      if (comic.isVolumeWork) {
        unawaited(refresh());
      } else {
        await refresh();
      }
    }
  }
}
