import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/features/local_comics/download.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

typedef _ChapterOption = ({String id, String title, String? group});
typedef _DownloadSelection = ({bool asImages, List<String>? chapters});

bool isCloudDownloadSource(ComicSource source) =>
    RemoteLibraryEngines.find(source.key) != null ||
    source.key == RemoteLibrarySource.sourceKey;

Future<void> downloadComicChapters(
  BuildContext context,
  ComicDetails comic,
) async {
  final source = ComicSource.find(comic.sourceKey);
  if (source == null || source.loadComicPages == null) return;
  final manager = LocalManager();
  final type = comic.comicType;
  if (manager.isDownloading(comic.id, type)) {
    context.showMessage(message: "The comic is downloading".tl);
    return;
  }
  final chapters = comic.chapters;
  final isCloud = isCloudDownloadSource(source);
  final isSingleArchive =
      isCloud && !comic.id.endsWith('/') && isComicVolumeFileName(comic.id);
  final localComic = manager.find(comic.id, type);
  final cloudOriginal = localComic?.cloudOriginal;
  final complete = cloudOriginal != null
      ? (chapters == null || isSingleArchive) &&
            cloudOriginal.chapters.isNotEmpty &&
            !cloudOriginal.isIncomplete
      : chapters == null && manager.isDownloaded(comic.id, type, 0);
  if (complete) {
    context.showMessage(message: "The comic is downloaded".tl);
    return;
  }

  _DownloadSelection? selection = (asImages: false, chapters: null);
  if (chapters != null || isCloud) {
    selection = null;
    final options = chapters == null
        ? null
        : <_ChapterOption>[
            if (chapters.isGrouped)
              for (final group in chapters.groups)
                for (final entry in chapters.getGroup(group).entries)
                  (
                    id: entry.key,
                    title: entry.value,
                    group: chapters.groupCount > 1 ? group : null,
                  )
            else
              for (final entry in chapters.allChapters.entries)
                (id: entry.key, title: entry.value, group: null),
          ];
    await showSideBar(
      context,
      _SelectDownloadChapter(
        chapters: options,
        isCloud: isCloud,
        isSingleArchive: isSingleArchive,
        existingAsImages: isCloud && localComic != null
            ? cloudOriginal == null
            : null,
        finishSelect: (value) => selection = value,
        downloaded: localComic?.downloadedChapters.toSet() ?? const {},
      ),
    );
    if (selection == null || !context.mounted) return;
    if (manager.isDownloading(comic.id, type)) {
      context.showMessage(message: "The comic is downloading".tl);
      return;
    }
  }
  final chosen = selection!;
  manager.addTask(
    createComicDownloadTask(
      source: source,
      comicId: comic.id,
      comic: comic,
      chapters: chosen.chapters,
      asImages: chosen.asImages,
    ),
  );
  context.showMessage(message: "Download started".tl);
}

class _SelectDownloadChapter extends StatefulWidget {
  const _SelectDownloadChapter({
    required this.chapters,
    required this.isCloud,
    required this.isSingleArchive,
    required this.existingAsImages,
    required this.finishSelect,
    required this.downloaded,
  });

  final List<_ChapterOption>? chapters;
  final bool isCloud;
  final bool isSingleArchive;
  final bool? existingAsImages;
  final void Function(_DownloadSelection) finishSelect;
  final Set<String> downloaded;

  @override
  State<_SelectDownloadChapter> createState() => _SelectDownloadChapterState();
}

class _SelectDownloadChapterState extends State<_SelectDownloadChapter> {
  final _selected = <String>{};
  late final _downloadable = {
    for (final chapter in widget.chapters ?? const <_ChapterOption>[])
      if (!widget.downloaded.contains(chapter.id)) chapter.id,
  };
  bool _asImages = false;

  void _submit(List<String>? chapters) {
    widget.finishSelect((asImages: _asImages, chapters: chapters));
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final wholeFile = widget.isSingleArchive && !_asImages;
    final chapters = wholeFile ? null : widget.chapters;
    final existingAsImages = widget.existingAsImages;
    final mismatch = existingAsImages != null && existingAsImages != _asImages;
    final String? formatHint;
    if (mismatch) {
      formatHint = existingAsImages
          ? "This comic is already saved as images. Enable Download as images to add more."
                .tl
          : "This comic already has original downloads. Clear Download as images to add more."
                .tl;
    } else if (wholeFile && widget.chapters != null) {
      formatHint =
          "The original is one file. Enable Download as images to select chapters inside it."
              .tl;
    } else {
      formatHint = null;
    }
    return Scaffold(
      appBar: Appbar(
        title: Text("Download".tl),
        backgroundColor: context.colorScheme.surfaceContainerLow,
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: ListView.builder(
              padding: EdgeInsets.zero,
              itemCount: (chapters?.length ?? 0) + (widget.isCloud ? 1 : 0),
              itemBuilder: (context, i) {
                if (widget.isCloud && i == 0) {
                  return CheckboxListTile(
                    title: Text("Download as images".tl),
                    subtitle: formatHint == null ? null : Text(formatHint),
                    value: _asImages,
                    onChanged: (checked) {
                      setState(() => _asImages = checked == true);
                    },
                  );
                }
                final chapter = chapters![widget.isCloud ? i - 1 : i];
                final downloaded = widget.downloaded.contains(chapter.id);
                final group = chapter.group;
                return CheckboxListTile(
                  title: Text(chapter.title),
                  subtitle: group == null ? null : Text(group),
                  value: downloaded || _selected.contains(chapter.id),
                  onChanged: downloaded || mismatch
                      ? null
                      : (checked) {
                          setState(() {
                            if (checked == true) {
                              _selected.add(chapter.id);
                            } else {
                              _selected.remove(chapter.id);
                            }
                          });
                        },
                );
              },
            ),
          ),
          if (chapters != null && _downloadable.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Text("All chapters downloaded".tl),
            ),
          Container(
            height: 50,
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: context.colorScheme.outlineVariant),
              ),
            ),
            child: Row(
              children: [
                const SizedBox(width: 16),
                if (chapters != null) ...[
                  Expanded(
                    child: TextButton(
                      onPressed: mismatch || _downloadable.isEmpty
                          ? null
                          : () => _submit(_downloadable.toList()),
                      child: Text("Download All".tl),
                    ),
                  ),
                  const SizedBox(width: 16),
                ],
                Expanded(
                  child: FilledButton(
                    onPressed:
                        mismatch || (chapters != null && _selected.isEmpty)
                        ? null
                        : () => _submit(
                            chapters == null ? null : _selected.toList(),
                          ),
                    child: Text(
                      (chapters != null
                              ? "Download Selected"
                              : wholeFile
                              ? "Download original file"
                              : "Download")
                          .tl,
                    ),
                  ),
                ),
                const SizedBox(width: 16),
              ],
            ),
          ),
          SizedBox(height: MediaQuery.of(context).padding.bottom),
        ],
      ),
    );
  }
}
