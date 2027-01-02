import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/selection_bar.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/file_interaction.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/translations.dart';

class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  String logLevelToShow = "all";

  String _levelLabel(LogLevel level) => switch (level) {
    LogLevel.info => 'Information'.tl,
    LogLevel.warning => 'Warning'.tl,
    LogLevel.error => 'Error'.tl,
  };

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final modern = context.modernTheme != null;
    final text = Theme.of(context).textTheme;
    var logToShow = logLevelToShow == "all"
        ? Log.logs
        : Log.logs.where((log) => log.level.name == logLevelToShow).toList();
    return Scaffold(
      appBar: Appbar(
        title: Text("Logs".tl),
        actions: selectionBarActions(context, [
          PopupMenuButton<String>(
            tooltip: 'Filter'.tl,
            initialValue: modern ? logLevelToShow : null,
            icon: Icon(
              Icons.filter_list_outlined,
              color: modern && logLevelToShow != 'all' ? colors.primary : null,
            ),
            position: PopupMenuPosition.under,
            onSelected: (level) => setState(() => logLevelToShow = level),
            itemBuilder: (context) => [
              PopupMenuItem(value: 'all', child: Text('All'.tl)),
              for (final level in LogLevel.values.reversed)
                PopupMenuItem(
                  value: level.name,
                  child: Text(_levelLabel(level)),
                ),
            ],
          ),
          PopupMenuButton<VoidCallback>(
            tooltip: 'More'.tl,
            icon: const Icon(Icons.more_horiz),
            position: PopupMenuPosition.under,
            onSelected: (action) => action(),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: () => setState(Log.clear),
                child: Text('Clear'.tl),
              ),
              PopupMenuItem(
                value: () {
                  Log.ignoreLimitation = true;
                  context.showMessage(message: 'Only valid for this run'.tl);
                },
                child: Text('Disable Length Limitation'.tl),
              ),
              PopupMenuItem(
                value: () => saveLog(Log().toString()),
                child: Text('Export'.tl),
              ),
            ],
          ),
        ]),
      ),
      body: PageContent(
        child: modern && logToShow.isEmpty
            ? Center(
                child: Text(
                  'No data'.tl,
                  style: text.bodyLarge?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              )
            : ListView.builder(
                reverse: true,
                primary: false,
                padding: modern
                    ? EdgeInsets.only(
                        top: 10,
                        bottom: 10 + context.padding.bottom,
                      )
                    : null,
                itemCount: logToShow.length,
                itemBuilder: (context, index) {
                  final log = logToShow[logToShow.length - index - 1];
                  final (background, foreground) = switch (log.level) {
                    LogLevel.info => (
                      colors.primaryContainer,
                      colors.onPrimaryContainer,
                    ),
                    LogLevel.warning => (
                      colors.tertiaryContainer,
                      colors.onTertiaryContainer,
                    ),
                    LogLevel.error => (
                      colors.errorContainer,
                      colors.onErrorContainer,
                    ),
                  };
                  final time = log.time.toString().split('.').first;
                  void copy() =>
                      Clipboard.setData(ClipboardData(text: log.content));
                  if (modern) {
                    return ModernPanel(
                      padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
                      child: SelectionArea(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Wrap(
                                    spacing: 8,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        log.title,
                                        style: text.titleSmall,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      DecoratedBox(
                                        decoration: ShapeDecoration(
                                          shape: const StadiumBorder(),
                                          color: background,
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 4,
                                          ),
                                          child: Text(
                                            _levelLabel(log.level),
                                            style: text.labelMedium?.copyWith(
                                              color: foreground,
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Copy'.tl,
                                  icon: const Icon(
                                    Icons.copy_outlined,
                                    size: 18,
                                  ),
                                  onPressed: copy,
                                ),
                              ],
                            ),
                            Text(
                              time,
                              style: text.bodySmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 10),
                            Padding(
                              padding: const EdgeInsetsDirectional.only(end: 8),
                              child: Text(
                                log.content,
                                style: text.bodyMedium?.copyWith(
                                  fontFamily: 'monospace',
                                  height: 1.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: SelectionArea(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: AlignmentDirectional.centerStart,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: colors.surfaceContainerHighest,
                                      borderRadius: BorderRadius.circular(16),
                                    ),
                                    padding: const EdgeInsets.fromLTRB(
                                      5,
                                      0,
                                      5,
                                      1,
                                    ),
                                    child: Text(
                                      log.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 3),
                              Container(
                                decoration: BoxDecoration(
                                  color: background,
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                padding: const EdgeInsets.fromLTRB(5, 0, 5, 1),
                                child: Text(
                                  _levelLabel(log.level),
                                  style: TextStyle(color: foreground),
                                ),
                              ),
                            ],
                          ),
                          Text(log.content),
                          Text(time),
                          TextButton(
                            style: actionButtonStyle,
                            onPressed: copy,
                            child: Text("Copy".tl),
                          ),
                          const Divider(),
                        ],
                      ),
                    ),
                  );
                },
              ),
      ),
    );
  }

  void saveLog(String log) async {
    await Log.flush();
    saveFile(data: utf8.encode(log), filename: 'log.txt');
  }
}
