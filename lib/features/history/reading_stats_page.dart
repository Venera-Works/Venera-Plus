import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/features/history/history_manager.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/routing/settings.dart';

class ReadingStatsPage extends StatefulWidget {
  const ReadingStatsPage({super.key});

  @override
  State<ReadingStatsPage> createState() => _ReadingStatsPageState();
}

class _ReadingStatsPageState extends State<ReadingStatsPage> {
  @override
  void initState() {
    super.initState();
    HistoryManager().addListener(_onHistoryChanged);
  }

  @override
  void dispose() {
    HistoryManager().removeListener(_onHistoryChanged);
    super.dispose();
  }

  void _onHistoryChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final manager = HistoryManager();
    final histories = manager.getAllByReadDuration();
    final totalDuration = Duration(
      milliseconds: manager.getTotalReadDurationMs(),
    );
    final longestReadTitle = histories.isEmpty ? null : histories.first.title;

    final modern = context.modernTheme;
    Widget buildHistory(BuildContext context, int index) {
      final history = histories[index];
      final duration = formatReadingDuration(
        Duration(milliseconds: history.readDurationMs),
      );
      return LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 520;
          final subtitle = history.subtitle.isEmpty
              ? null
              : Text(
                  history.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                );
          return ListTile(
            leading: SizedBox(
              width: 32,
              child: Text(
                '${index + 1}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: context.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            title: Text(
              history.title,
              maxLines: compact ? null : 2,
              overflow: compact ? null : TextOverflow.ellipsis,
            ),
            subtitle: compact
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [?subtitle, Text(duration)],
                  )
                : subtitle,
            trailing: compact
                ? null
                : Text(
                    duration,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
          );
        },
      );
    }

    return Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(
            title: Text('Reading statistics'.tl),
            actions: selectionBarActions(context, [
              IconButton(
                icon: const Icon(Icons.clear_all),
                tooltip: 'Clear reading statistics'.tl,
                onPressed: histories.isEmpty
                    ? null
                    : () => showConfirmDialog(
                        context: context,
                        title: 'Clear reading statistics'.tl,
                        content:
                            'Clear all reading statistics? Reading history and progress will be kept.'
                                .tl,
                        confirmText: 'Clear',
                        btnColor: context.colorScheme.error,
                        onConfirm: () async {
                          await manager.clearReadingStatistics();
                        },
                      ),
              ).markSetting(context, SettingEntry.clearReadingStats),
            ]),
          ),
          SliverToBoxAdapter(
            child: ReadingStatsSummary(
              totalDuration: totalDuration,
              comicCount: manager.countWithReadDuration(),
              mostReadTitle: longestReadTitle,
            ),
          ),
          SliverToBoxAdapter(
            child: modern == null
                ? ListTile(title: Text('Reading time by comic'.tl))
                : Padding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 10),
                    child: Row(
                      children: [
                        Icon(
                          Icons.bar_chart_outlined,
                          size: 20,
                          color: context.colorScheme.primary,
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Semantics(
                            header: true,
                            child: Text(
                              'Reading time by comic'.tl,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
          if (histories.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: Text('No reading time recorded'.tl)),
            )
          else if (modern == null)
            SliverList.builder(
              itemCount: histories.length,
              itemBuilder: buildHistory,
            )
          else
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: DecoratedSliver(
                decoration: BoxDecoration(
                  color: context.colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(modern.panelRadius),
                ),
                sliver: SliverList.separated(
                  itemCount: histories.length,
                  itemBuilder: buildHistory,
                  separatorBuilder: (context, index) => Divider(
                    height: 1,
                    indent: 16,
                    endIndent: 16,
                    color: context.colorScheme.outlineVariant,
                  ),
                ),
              ),
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
        ],
      ),
    );
  }
}

class ReadingStatsSummary extends StatelessWidget {
  const ReadingStatsSummary({
    super.key,
    required this.totalDuration,
    required this.comicCount,
    required this.mostReadTitle,
  });

  final Duration totalDuration;
  final int comicCount;
  final String? mostReadTitle;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    return Container(
      width: double.infinity,
      margin: modern == null ? null : const EdgeInsets.fromLTRB(16, 16, 16, 0),
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerLow,
        borderRadius: modern == null
            ? null
            : BorderRadius.circular(modern.panelRadius),
      ),
      padding: modern == null
          ? const EdgeInsets.fromLTRB(24, 28, 24, 24)
          : const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            formatReadingDuration(totalDuration),
            style: Theme.of(context).textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: modern == null ? null : context.colorScheme.primary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Total reading time'.tl,
            style: TextStyle(color: context.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 560;
              final trackedComics = _SummaryMetric(
                label: 'Comics tracked'.tl,
                value: comicCount.toString(),
                compact: compact,
              );
              final mostRead = _SummaryMetric(
                label: 'Most-read comic'.tl,
                value: mostReadTitle ?? 'No reading time recorded'.tl,
                compact: compact,
              );
              if (compact) {
                return Column(
                  children: [
                    trackedComics,
                    Divider(
                      height: 1,
                      color: context.colorScheme.outlineVariant,
                    ),
                    mostRead,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: trackedComics),
                  const SizedBox(width: 32),
                  Expanded(child: mostRead),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _SummaryMetric extends StatelessWidget {
  const _SummaryMetric({
    required this.label,
    required this.value,
    required this.compact,
  });

  final String label;
  final String value;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: TextStyle(color: context.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Text(
                value,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(color: context.colorScheme.onSurfaceVariant),
        ),
        const SizedBox(height: 6),
        Text(
          value,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

String formatReadingDuration(Duration duration) {
  final minutes = duration.inMinutes;
  if (duration <= Duration.zero) return '0 min'.tl;
  if (minutes == 0) return 'Less than a minute'.tl;

  final hours = duration.inHours;
  if (hours == 0) {
    return '@minutes min'.tlParams({'minutes': minutes});
  }
  return '@hours h @minutes min'.tlParams({
    'hours': hours,
    'minutes': minutes.remainder(60),
  });
}
