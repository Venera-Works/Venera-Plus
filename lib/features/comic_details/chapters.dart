import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/chapter_order.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class ComicChaptersView extends StatelessWidget {
  const ComicChaptersView({
    super.key,
    required this.chapters,
    this.pageCounts = const {},
    this.chapterGroups = const {},
    this.downloadedChapters = const {},
    this.readableChapters,
    this.history,
    required this.readChapter,
  });

  final ComicChapters chapters;

  final Map<String, int> pageCounts;

  final Map<String, String> chapterGroups;
  final Set<String> downloadedChapters;
  final Set<String>? readableChapters;

  final History? history;

  final void Function(int chapter, int? group)? readChapter;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appdata.settings,
      builder: (context, _) => _buildChapters(ChapterListOrder.current),
    );
  }

  Widget _buildChapters(ChapterListOrder order) {
    if (!chapters.isGrouped && chapterGroups.isNotEmpty) {
      final groups = <String, Map<String, String>>{};
      final chapterIndices = <String, int>{};
      String? currentGroup;
      var chapterIndex = 0;
      for (final id in chapters.ids) {
        final group = chapterGroups[id] ?? 'Chapters'.tl;
        final title = chapters[id]!;
        (groups[group] ??= {})[id] = title.startsWith('$group/')
            ? title.substring(group.length + 1)
            : title;
        chapterIndices[id] = ++chapterIndex;
        if (history?.group == null && history?.ep == chapterIndex) {
          currentGroup = group;
        }
      }
      return _GroupedComicChapters(
        chapters: ComicChapters.grouped(groups),
        order: order,
        chapterIndices: chapterIndices,
        pageCounts: pageCounts,
        downloadedChapters: downloadedChapters,
        readableChapters: readableChapters,
        history: history,
        initialGroup: currentGroup == null
            ? 1
            : groups.keys.toList().indexOf(currentGroup) + 1,
        readChapter: readChapter == null
            ? null
            : (chapter, group) {
                final id = groups.values
                    .elementAt(group! - 1)
                    .keys
                    .elementAt(chapter - 1);
                readChapter!(chapterIndices[id]!, null);
              },
      );
    }
    return chapters.isGrouped
        ? _GroupedComicChapters(
            chapters: chapters,
            order: order,
            pageCounts: pageCounts,
            downloadedChapters: downloadedChapters,
            readableChapters: readableChapters,
            history: history,
            readChapter: readChapter,
          )
        : _NormalComicChapters(
            chapters: chapters,
            order: order,
            pageCounts: pageCounts,
            downloadedChapters: downloadedChapters,
            readableChapters: readableChapters,
            history: history,
            readChapter: readChapter,
          );
  }
}

Widget _chapterHeading(BuildContext context, int count) {
  final modern = context.modernTheme != null;
  return SliverToBoxAdapter(
    child: ListTile(
      title: modern
          ? Row(
              children: [
                Flexible(
                  child: Text(
                    'Chapters'.tl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: context.colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 13,
                      color: context.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            )
          : Text('Chapters'.tl),
      trailing: ChapterOrderButton(
        compact: modern && MediaQuery.textScalerOf(context).scale(14) > 18,
      ),
    ),
  );
}

class _NormalComicChapters extends StatefulWidget {
  const _NormalComicChapters({
    required this.chapters,
    required this.order,
    required this.pageCounts,
    required this.downloadedChapters,
    required this.readableChapters,
    this.history,
    required this.readChapter,
  });

  final ComicChapters chapters;
  final ChapterListOrder order;

  final Map<String, int> pageCounts;
  final Set<String> downloadedChapters;
  final Set<String>? readableChapters;

  final History? history;

  final void Function(int chapter, int? group)? readChapter;

  @override
  State<_NormalComicChapters> createState() => _NormalComicChaptersState();
}

class _NormalComicChaptersState extends State<_NormalComicChapters> {
  bool showAll = false;

  @override
  Widget build(BuildContext context) {
    final chapters = widget.chapters;
    final entries = widget.order.entries(chapters.allChapters);
    return SliverLayoutBuilder(
      builder: (context, constrains) {
        int length = chapters.length;
        bool canShowAll = showAll;
        if (!showAll) {
          var width = constrains.crossAxisExtent - 16;
          var crossItems = width ~/ 200;
          if (width % 200 != 0) {
            crossItems += 1;
          }
          length = math.min(length, crossItems * 8);
          if (length == chapters.length) {
            canShowAll = true;
          }
        }

        return SliverMainAxisGroup(
          slivers: [
            _chapterHeading(context, chapters.length),
            SliverGrid(
              delegate: SliverChildBuilderDelegate((context, i) {
                final (index, entry) = entries[i];
                final chapter = index + 1;
                final readable =
                    widget.readableChapters?.contains(entry.key) ?? true;
                final visited =
                    widget.history?.readEpisode.contains(chapter.toString()) ??
                    false;
                final current =
                    context.modernTheme != null &&
                    readable &&
                    widget.history?.group == null &&
                    widget.history?.ep == chapter;
                return _ChapterTile(
                  onTap: widget.readChapter == null || !readable
                      ? null
                      : () => widget.readChapter!(chapter, null),
                  label: _ChapterLabel(
                    title: entry.value,
                    pageCount: widget.pageCounts[entry.key],
                    visited: visited,
                    current: current,
                    downloaded: widget.downloadedChapters.contains(entry.key),
                    readable: readable,
                  ),
                );
              }, childCount: length),
              gridDelegate: SliverGridDelegateWithFixedHeight(
                maxCrossAxisExtent: 250,
                itemHeight: _chapterGridHeight(
                  context,
                  chapters.ids,
                  widget.pageCounts,
                ),
              ),
            ).sliverPadding(const EdgeInsets.symmetric(horizontal: 8)),
            if (!canShowAll)
              SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.center,
                  child: TextButton.icon(
                    icon: const Icon(Icons.arrow_drop_down),
                    onPressed: () {
                      setState(() {
                        showAll = true;
                      });
                    },
                    label: Text("${"Show all".tl} (${chapters.length})"),
                  ).paddingTop(12),
                ),
              ),
            if (context.modernTheme == null)
              const SliverToBoxAdapter(child: Divider()),
          ],
        );
      },
    );
  }
}

class _GroupedComicChapters extends StatefulWidget {
  const _GroupedComicChapters({
    required this.chapters,
    required this.order,
    required this.pageCounts,
    required this.downloadedChapters,
    required this.readableChapters,
    this.initialGroup,
    this.history,
    this.chapterIndices,
    required this.readChapter,
  });

  final int? initialGroup;

  final ComicChapters chapters;
  final ChapterListOrder order;

  final Map<String, int> pageCounts;
  final Set<String> downloadedChapters;
  final Set<String>? readableChapters;
  final Map<String, int>? chapterIndices;
  final History? history;

  final void Function(int chapter, int? group)? readChapter;

  @override
  State<_GroupedComicChapters> createState() => _GroupedComicChaptersState();
}

class _GroupedComicChaptersState extends State<_GroupedComicChapters>
    with TickerProviderStateMixin {
  bool showAll = false;

  late History? history;

  late TabController tabController;

  late int index;

  @override
  void initState() {
    super.initState();
    history = widget.history;
    index = ((widget.initialGroup ?? history?.group ?? 1) - 1).clamp(
      0,
      math.max(0, widget.chapters.groupCount - 1),
    );
    _createTabController();
  }

  void _createTabController() {
    tabController = TabController(
      initialIndex: index,
      length: widget.chapters.groupCount,
      vsync: this,
    );
    tabController.addListener(onTabChange);
  }

  void onTabChange() {
    if (index != tabController.index) {
      setState(() {
        index = tabController.index;
      });
    }
  }

  @override
  void didUpdateWidget(covariant _GroupedComicChapters oldWidget) {
    super.didUpdateWidget(oldWidget);
    history = widget.history;
    if (tabController.length != widget.chapters.groupCount) {
      tabController.removeListener(onTabChange);
      tabController.dispose();
      index = index.clamp(0, math.max(0, widget.chapters.groupCount - 1));
      _createTabController();
    }
  }

  @override
  void dispose() {
    tabController.removeListener(onTabChange);
    tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chapters = widget.chapters;
    if (chapters.groupCount == 0) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }
    final group = chapters.getGroupByIndex(index);
    final entries = widget.order.entries(group);
    return SliverLayoutBuilder(
      builder: (context, constrains) {
        int length = group.length;
        bool canShowAll = showAll;
        if (!showAll) {
          var width = constrains.crossAxisExtent - 16;
          var crossItems = width ~/ 200;
          if (width % 200 != 0) {
            crossItems += 1;
          }
          length = math.min(length, crossItems * 8);
          if (length == group.length) {
            canShowAll = true;
          }
        }

        return SliverMainAxisGroup(
          slivers: [
            _chapterHeading(context, chapters.length),
            SliverToBoxAdapter(
              child: AppTabBar(
                key: ValueKey(chapters.groupCount),
                withUnderLine: false,
                controller: tabController,
                tabs: chapters.groups.map((e) => Tab(text: e)).toList(),
              ),
            ),
            SliverPadding(padding: const EdgeInsets.only(top: 8)),
            SliverGrid(
              delegate: SliverChildBuilderDelegate((context, displayIndex) {
                final (i, entry) = entries[displayIndex];
                final readable =
                    widget.readableChapters?.contains(entry.key) ?? true;
                bool visited = false;
                bool current = false;
                if (history != null) {
                  if (widget.chapterIndices != null) {
                    final chapter = widget.chapterIndices![entry.key];
                    final rawIndex = chapter?.toString();
                    current = history!.group == null && history!.ep == chapter;
                    visited =
                        rawIndex != null &&
                        history!.readEpisode.contains(rawIndex);
                  } else {
                    var chapterIndex = 0;
                    for (var j = 0; j < chapters.groupCount; j++) {
                      if (j == index) {
                        chapterIndex += i;
                        break;
                      }
                      chapterIndex += chapters.getGroupByIndex(j).length;
                    }
                    current = history!.group == null
                        ? history!.ep == chapterIndex + 1
                        : history!.group == index + 1 && history!.ep == i + 1;
                    String rawIndex = (chapterIndex + 1).toString();
                    String groupedIndex = "${index + 1}-${i + 1}";
                    visited =
                        history!.readEpisode.contains(groupedIndex) ||
                        history!.readEpisode.contains(rawIndex);
                  }
                }
                current = current && readable && context.modernTheme != null;
                return _ChapterTile(
                  onTap: widget.readChapter == null || !readable
                      ? null
                      : () => widget.readChapter!(i + 1, index + 1),
                  label: _ChapterLabel(
                    title: entry.value,
                    pageCount: widget.pageCounts[entry.key],
                    visited: visited,
                    current: current,
                    downloaded: widget.downloadedChapters.contains(entry.key),
                    readable: readable,
                  ),
                );
              }, childCount: length),
              gridDelegate: SliverGridDelegateWithFixedHeight(
                maxCrossAxisExtent: 250,
                itemHeight: _chapterGridHeight(
                  context,
                  chapters.ids,
                  widget.pageCounts,
                ),
              ),
            ).sliverPadding(const EdgeInsets.symmetric(horizontal: 8)),
            if (!canShowAll)
              SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.center,
                  child: TextButton.icon(
                    icon: const Icon(Icons.arrow_drop_down),
                    onPressed: () {
                      setState(() {
                        showAll = true;
                      });
                    },
                    label: Text("${"Show all".tl} (${group.length})"),
                  ).paddingTop(12),
                ),
              ),
            if (context.modernTheme == null)
              const SliverToBoxAdapter(child: Divider()),
          ],
        );
      },
    );
  }
}

double _chapterGridHeight(
  BuildContext context,
  Iterable<String> ids,
  Map<String, int> pageCounts,
) {
  final withCount = ids.any((id) => (pageCounts[id] ?? 0) > 0);
  final scaler = MediaQuery.textScalerOf(context);
  if (context.modernTheme != null) {
    final lines =
        scaler.scale(14) * 1.3 + (withCount ? scaler.scale(11) * 1.3 + 2 : 0);
    return math.max(56, 24 + lines);
  }
  if (!withCount) return 48;
  return math.max(56, 16 + scaler.scale(14) * 1.3 + scaler.scale(11) * 1.3);
}

class _ChapterTile extends StatelessWidget {
  const _ChapterTile({required this.label, required this.onTap});

  final _ChapterLabel label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    final radius = BorderRadius.circular(modern?.controlRadius ?? 12);
    final tile = Material(
      color: label.current
          ? colors.primaryContainer
          : colors.surfaceContainerLow,
      animationDuration: modern == null
          ? kThemeChangeDuration
          : AnimationPolicy.durationOf(context, ModernTheme.feedback),
      borderRadius: radius,
      child: ClickInkWell(
        onTap: onTap,
        borderRadius: radius,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Center(child: label),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.all(4),
      child: modern != null && onTap != null
          ? ModernPress(liftOnHover: true, child: tile)
          : tile,
    );
  }
}

class _ChapterLabel extends StatelessWidget {
  const _ChapterLabel({
    required this.title,
    this.pageCount,
    required this.visited,
    required this.current,
    required this.downloaded,
    required this.readable,
  });

  final String title;
  final int? pageCount;
  final bool visited;
  final bool current;
  final bool downloaded;
  final bool readable;

  @override
  Widget build(BuildContext context) {
    final count = pageCount;
    final hasCount = count != null && count > 0;
    final dimmed = visited || !readable;
    Widget titleText = Text(
      title,
      maxLines: 1,
      textAlign: TextAlign.center,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: current
            ? context.colorScheme.onPrimaryContainer
            : dimmed
            ? context.colorScheme.outline
            : null,
        fontWeight: current ? FontWeight.w600 : null,
        fontSize: hasCount || context.modernTheme != null ? 14 : null,
        height: hasCount || context.modernTheme != null ? 1.3 : null,
      ),
    );
    if (downloaded || current) {
      titleText = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (current) ...[
            Icon(
              Icons.menu_book_rounded,
              size: 15,
              color: context.colorScheme.onPrimaryContainer,
            ),
            const SizedBox(width: 4),
          ],
          Flexible(child: titleText),
          if (downloaded) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: 'Downloaded'.tl,
              child: Icon(
                Icons.download_done_rounded,
                size: 16,
                color: current
                    ? context.colorScheme.onPrimaryContainer
                    : context.colorScheme.secondary,
              ),
            ),
          ],
        ],
      );
    }
    if (!hasCount) return titleText;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        titleText,
        const SizedBox(height: 2),
        Text(
          '${"Pages".tl}: $count',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11,
            height: 1.3,
            color: current
                ? context.colorScheme.onPrimaryContainer
                : dimmed
                ? context.colorScheme.outline
                : context.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}
