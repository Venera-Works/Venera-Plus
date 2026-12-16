import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/features/local_comics/download.dart';
import 'package:venera_plus/features/local_comics/local.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class DownloadingPage extends StatefulWidget {
  const DownloadingPage({super.key});

  @override
  State<DownloadingPage> createState() => _DownloadingPageState();
}

class _DownloadingPageState extends State<DownloadingPage> {
  DownloadTask? firstTask;

  @override
  void initState() {
    super.initState();
    final manager = LocalManager();
    firstTask = manager.currentDownloadTask;
    firstTask?.addListener(update);
    manager.addListener(update);
  }

  @override
  void dispose() {
    LocalManager().removeListener(update);
    firstTask?.removeListener(update);
    super.dispose();
  }

  void update() {
    var currentFirstTask = LocalManager().currentDownloadTask;
    if (!identical(currentFirstTask, firstTask)) {
      firstTask?.removeListener(update);
      firstTask = currentFirstTask;
      firstTask?.addListener(update);
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final tasks = LocalManager().downloadingTasks;
    return PopUpWidgetScaffold(
      title: 'Downloading'.tl,
      body: ListView.builder(
        itemCount: tasks.length + 1,
        itemBuilder: (BuildContext context, int i) {
          if (i == 0) {
            return buildTop();
          }
          final task = tasks[i - 1];
          return Card(
            key: ObjectKey(task),
            elevation: 0,
            color: context.colorScheme.surfaceContainerLow,
            margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: _DownloadTaskTile(task: task),
          );
        },
      ),
    );
  }

  Widget buildTop() {
    int speed = 0;
    var first = LocalManager().currentDownloadTask;
    speed = first?.speed ?? 0;
    final isError = first?.isError == true;
    return Container(
      height: 48,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: context.colorScheme.outlineVariant,
            width: 0.6,
          ),
        ),
      ),
      child: Row(
        children: [
          if (isError)
            Text("Error".tl, style: ts.s18.bold)
          else if (first?.isPaused == true)
            Text("Paused".tl, style: ts.s18.bold)
          else if (first is CloudOriginalDownloadTask && first.isFinalizing)
            Expanded(
              child: Text(
                first.message,
                style: ts.s18.bold,
                overflow: TextOverflow.ellipsis,
              ),
            )
          else
            Text("${bytesToReadableString(speed)}/s", style: ts.s18.bold),
          if (first is! CloudOriginalDownloadTask || !first.isFinalizing)
            const Spacer(),
          if (first != null && (isError || first.isPaused))
            OutlinedButton(
              child: Row(
                children: [
                  Icon(isError ? Icons.refresh : Icons.play_arrow, size: 18),
                  const SizedBox(width: 4),
                  Text(isError ? "Retry".tl : "Start".tl),
                ],
              ),
              onPressed: () {
                LocalManager().resumeTask(first);
              },
            )
          else if (first != null)
            OutlinedButton(
              child: Row(
                children: [
                  const Icon(Icons.pause, size: 18),
                  const SizedBox(width: 4),
                  Text("Pause".tl),
                ],
              ),
              onPressed: () {
                LocalManager().pauseTask(first);
              },
            ),
        ],
      ).paddingHorizontal(16),
    );
  }
}

class _DownloadTaskTile extends StatefulWidget {
  const _DownloadTaskTile({required this.task});

  final DownloadTask task;

  @override
  State<_DownloadTaskTile> createState() => _DownloadTaskTileState();
}

class _DownloadTaskTileState extends State<_DownloadTaskTile> {
  late DownloadTask task;

  @override
  void initState() {
    task = widget.task;
    task.addListener(update);
    super.initState();
  }

  @override
  void dispose() {
    task.removeListener(update);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _DownloadTaskTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.task, widget.task)) {
      task.removeListener(update);
      task = widget.task;
      task.addListener(update);
    }
  }

  void update() {
    setState(() {});
  }

  void _cancelTask() {
    final task = this.task;
    if (!task.mayDeletePartialOutput) {
      task.cancel();
      return;
    }
    showConfirmDialog(
      context: context,
      title: 'Cancel download'.tl,
      content:
          'Cancelling deletes unfinished download progress. Pause to keep your progress.'
              .tl,
      confirmText: 'Cancel download',
      btnColor: context.colorScheme.error,
      onConfirm: () {
        if (LocalManager().downloadingTasks.any(
          (queued) => identical(queued, task),
        )) {
          task.cancel();
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final task = widget.task;
    final manager = LocalManager();
    final isCurrent = identical(task, manager.currentDownloadTask);
    final images = task is ImagesDownloadTask ? task : null;
    final chapter = images?.chapterProgress;
    final hasOwnAction =
        (task.isError || task.isPausedByUser) &&
        !task.isAwaitingMissingPages &&
        !isCurrent;
    return Container(
      constraints: const BoxConstraints(minHeight: 136),
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      child: Row(
        children: [
          Container(
            width: 82,
            height: 112,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: context.colorScheme.primaryContainer,
            ),
            clipBehavior: Clip.antiAlias,
            child: widget.task.cover == null
                ? null
                : Image(
                    image: CachedImageProvider(widget.task.cover!),
                    filterQuality: FilterQuality.medium,
                    fit: BoxFit.cover,
                  ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.task.title,
                        style: Theme.of(context).textTheme.bodyMedium,
                        maxLines: 2,
                      ),
                    ),
                    MenuButton(
                      entries: [
                        if (task case final ImagesDownloadTask images)
                          MenuEntry(
                            icon: images.skipUnavailableImages
                                ? Icons.check_box
                                : Icons.check_box_outline_blank,
                            text: 'Continue past unavailable images'.tl,
                            onClick: () => images.updateSkipUnavailableImages(
                              !images.skipUnavailableImages,
                            ),
                          ),
                        MenuEntry(
                          icon: Icons.close,
                          text:
                              (task.isAwaitingMissingPages
                                      ? 'Remove from queue'
                                      : 'Cancel')
                                  .tl,
                          onClick: _cancelTask,
                        ),
                        if (task.isAwaitingMissingPages)
                          MenuEntry(
                            icon: Icons.refresh,
                            text: 'Retry missing images'.tl,
                            onClick: () => LocalManager().resumeTask(task),
                          )
                        else if (!isCurrent &&
                            !identical(
                              task,
                              manager.downloadingTasks.firstOrNull,
                            ))
                          MenuEntry(
                            icon: Icons.vertical_align_top,
                            text: 'Move To First'.tl,
                            onClick: () => LocalManager().moveToFirst(task),
                          ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (task is CloudOriginalDownloadTask ||
                    !task.isPaused ||
                    task.isError ||
                    task.isAwaitingMissingPages)
                  InkWell(
                    onTap: () => showDialog<void>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text(task.title),
                        content: SingleChildScrollView(
                          child: SelectableText(task.message),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Clipboard.setData(
                              ClipboardData(text: task.message),
                            ),
                            child: Text('Copy'.tl),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(context),
                            child: Text('Close'.tl),
                          ),
                        ],
                      ),
                    ),
                    child: Text(
                      widget.task.message,
                      style: ts.s12,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                if (task.isPausedByUser &&
                    !task.isError &&
                    !task.isAwaitingMissingPages &&
                    task is! CloudOriginalDownloadTask)
                  Text('Paused'.tl, style: ts.s12),
                if (chapter != null)
                  Text(
                    [
                      '${'Chapter'.tl} ${chapter.number}/${chapter.total}',
                      if (chapter.pages != null &&
                          chapter.downloadedPages != null)
                        '${'Page'.tl} ${chapter.downloadedPages}/${chapter.pages}',
                    ].join(' · '),
                    style: ts.s12,
                  ),
                const SizedBox(height: 4),
                LinearProgressIndicator(
                  value:
                      images?.hasKnownTotalPageCount == false && !task.isPaused
                      ? null
                      : task.progress,
                ),
                if (hasOwnAction)
                  TextButton.icon(
                    icon: Icon(task.isError ? Icons.refresh : Icons.play_arrow),
                    label: Text(task.isError ? 'Retry'.tl : 'Start'.tl),
                    onPressed: () => LocalManager().resumeTask(task),
                  ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
