import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/setting_tile.dart';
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
typedef _SingleVolume = ({String title, bool downloaded});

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
  final hasSingleVolume =
      isSingleArchive && (chapters == null || chapters.length == 1);
  final localComic = manager.find(comic.id, type);
  final cloudOriginal = localComic?.cloudOriginal;
  if (!hasSingleVolume) {
    final complete = cloudOriginal != null
        ? (chapters == null || isSingleArchive) &&
              cloudOriginal.chapters.isNotEmpty &&
              !cloudOriginal.isIncomplete
        : chapters == null && manager.isDownloaded(comic.id, type, 0);
    if (complete) {
      context.showMessage(message: "The comic is downloaded".tl);
      return;
    }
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
    final singleVolume = hasSingleVolume
        ? (
            title: options?.single.title ?? 'Full book'.tl,
            downloaded:
                localComic != null &&
                (cloudOriginal != null
                    ? manager.isDownloaded(comic.id, type)
                    : localComic.chapters == null
                    ? !localComic.isIncomplete
                    : localComic.downloadedChapters.contains(
                        options?.single.id,
                      )),
          )
        : null;
    await showSideBar(
      context,
      _SelectDownloadChapter(
        chapters: options,
        isCloud: isCloud,
        isSingleArchive: isSingleArchive,
        singleVolume: singleVolume,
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

class DownloadAsImagesTile extends StatelessWidget {
  const DownloadAsImagesTile({
    super.key,
    required this.value,
    required this.onChanged,
    this.hasWebsiteSources = false,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final bool hasWebsiteSources;

  @override
  Widget build(BuildContext context) {
    final help =
        'Check to save the comic as images only, or leave unchecked to download the original comic files (such as JPG, ZIP, or PDF)'
            .tl;
    return ListTile(
      title: SettingTitle(
        title: 'Download as images'.tl,
        help: hasWebsiteSources
            ? "$help\n\n${'This setting only applies to cloud library comics.'.tl}"
            : help,
      ),
      trailing: ExcludeFocus(
        child: Checkbox(
          value: value,
          onChanged: (checked) => onChanged(checked == true),
        ),
      ),
      onTap: () => onChanged(!value),
    );
  }
}

class _SelectDownloadChapter extends StatefulWidget {
  const _SelectDownloadChapter({
    required this.chapters,
    required this.isCloud,
    required this.isSingleArchive,
    required this.singleVolume,
    required this.existingAsImages,
    required this.finishSelect,
    required this.downloaded,
  });

  final List<_ChapterOption>? chapters;
  final bool isCloud;
  final bool isSingleArchive;
  final _SingleVolume? singleVolume;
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
      if (!_isDownloaded(chapter.id)) chapter.id,
  };
  bool _asImages = false;

  bool _isDownloaded(String id) =>
      widget.singleVolume?.downloaded ?? widget.downloaded.contains(id);

  void _submit(List<String>? chapters) {
    final existingAsImages = widget.existingAsImages;
    if (existingAsImages != null && existingAsImages != _asImages) {
      context.showMessage(
        message:
            (existingAsImages
                    ? 'This comic is already saved as images. Enable Download as images to add more.'
                    : 'This comic already has original downloads. Clear Download as images to add more.')
                .tl,
      );
      return;
    }
    widget.finishSelect((asImages: _asImages, chapters: chapters));
    context.pop();
  }

  @override
  Widget build(BuildContext context) {
    final wholeFile = widget.isSingleArchive && !_asImages;
    final chapters = wholeFile ? null : widget.chapters;
    final volume = widget.singleVolume;
    final rowCount = chapters?.length ?? (volume == null ? 0 : 1);
    final existingAsImages = widget.existingAsImages;
    final mismatch = existingAsImages != null && existingAsImages != _asImages;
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
              itemCount: rowCount + (widget.isCloud ? 1 : 0),
              itemBuilder: (context, i) {
                if (widget.isCloud && i == 0) {
                  return DownloadAsImagesTile(
                    value: _asImages,
                    onChanged: (checked) => setState(() => _asImages = checked),
                  );
                }
                if (chapters == null) {
                  return ListTile(
                    title: Text(volume!.title),
                    subtitle: volume.downloaded ? Text('Downloaded'.tl) : null,
                  );
                }
                final chapter = chapters[widget.isCloud ? i - 1 : i];
                final downloaded = _isDownloaded(chapter.id);
                final group = chapter.group;
                return CheckboxListTile(
                  title: Text(chapter.title),
                  subtitle: volume != null && downloaded
                      ? Text('Downloaded'.tl)
                      : group == null
                      ? null
                      : Text(group),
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
          if (volume == null && chapters != null && _downloadable.isEmpty)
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
                      onPressed: _downloadable.isEmpty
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
                        (chapters == null
                            ? volume?.downloaded == true
                            : _selected.isEmpty)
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
