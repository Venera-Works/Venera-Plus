import 'package:flutter/material.dart';
import 'package:venera_plus/features/settings/enhancement.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'gallery_page_plan.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'comic_image.dart';
import 'reader_page.dart';

String _reason(EnhancementIssue issue) => switch (issue) {
  EnhancementIssue.invalid => 'Invalid or unsupported image'.tl,
  EnhancementIssue.animated => 'Animated image skipped'.tl,
  EnhancementIssue.tooLarge => 'Output exceeds the image size limit'.tl,
  EnhancementIssue.unsupported => 'AI 2× requires Windows x64'.tl,
  EnhancementIssue.missingTool =>
    'AI tools not configured. The original stays visible.'.tl,
  EnhancementIssue.missingModel => 'Missing 2× weights for this preset'.tl,
  EnhancementIssue.family =>
    'Select exactly one model family for this engine'.tl,
  EnhancementIssue.preset =>
    'This model family does not support this preset'.tl,
  EnhancementIssue.sourceBudget =>
    'Source image exceeds the available memory budget'.tl,
  EnhancementIssue.reloadFailed =>
    'Page reload failed. The previous image was kept.'.tl,
  EnhancementIssue.texture => 'Enhanced image exceeds the texture budget'.tl,
  EnhancementIssue.hung =>
    'The previous process has not exited. This engine is paused.'.tl,
  EnhancementIssue.timeout => 'Enhancement timed out'.tl,
  EnhancementIssue.process => 'Enhancement failed. Check the tool and GPU.'.tl,
  EnhancementIssue.output => 'Invalid enhancement result'.tl,
  EnhancementIssue.paused =>
    'Backend paused after 3 failures. Update settings or reopen the reader.'.tl,
  EnhancementIssue.unavailable => 'Source bytes were released'.tl,
  EnhancementIssue.canceled => 'Enhancement canceled'.tl,
};

String _status(ComicImageState page) {
  final state = page.enhancementStatus.value;
  final size = state.size;
  if (state.busy) {
    if (state.mode == EnhancementMode.crisp) return 'Enhancing page…'.tl;
    return page.inferring.value
        ? 'AI 2× · Running inference…'.tl
        : 'AI 2× · Preparing…'.tl;
  }
  final reason = state.issue == null ? null : _reason(state.issue!);
  if (size == null || state.mode == EnhancementMode.off) {
    if (reason == null) return 'Original image'.tl;
    final failed = switch (state.issue) {
      EnhancementIssue.process ||
      EnhancementIssue.timeout ||
      EnhancementIssue.output ||
      EnhancementIssue.reloadFailed => true,
      _ => false,
    };
    final action = failed ? 'Failed'.tl : 'Skipped'.tl;
    return '${'Original image'.tl} · $action · $reason';
  }
  final label = page.comparing
      ? 'Slide to compare'.tl
      : page.showingAi
      ? 'AI 2× displayed'.tl
      : 'Crisp'.tl;
  final cost = state.cached ? 'Cached result'.tl : '${state.ms} ms';
  final result = '$label · ${size.width} × ${size.height} · $cost';
  return reason == null ? result : '$result · $reason';
}

/// A compact status opens the full controls. It only occupies toolbar space
/// while the reader menu is open.
class EnhancementSummary extends StatelessWidget {
  const EnhancementSummary({super.key, required this.onOpen});
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final reader = context.reader;
    return ListenableBuilder(
      listenable: reader.enhancementPageChanges,
      builder: (context, _) {
        final page = reader.visibleEnhancements.values.firstOrNull;
        if (page == null || !reader.eligibleForEnhancement(page)) {
          return const SizedBox.shrink();
        }
        return ListenableBuilder(
          listenable: Listenable.merge([
            page.enhancementStatus,
            page.inferring,
          ]),
          builder: (context, _) => FilledButton.tonalIcon(
            onPressed: onOpen,
            icon: const Icon(Icons.auto_fix_high_outlined, size: 18),
            label: Text(
              _status(page),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
      },
    );
  }
}

class EnhancementPanel extends StatefulWidget {
  const EnhancementPanel({super.key, required this.changes});
  final Listenable changes;

  @override
  State<EnhancementPanel> createState() => _EnhancementPanelState();
}

class _EnhancementPanelState extends State<EnhancementPanel> {
  EnhancementSlot? _selected;

  @override
  Widget build(BuildContext context) => Material(
    elevation: 4,
    borderRadius: BorderRadius.circular(16),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: ListenableBuilder(
        listenable: widget.changes,
        builder: (context, _) {
          final reader = context.reader;
          final pages = reader.visibleEnhancements.entries
              .where(
                (entry) =>
                    reader.eligibleForEnhancement(entry.value) &&
                    entry.value.slot == entry.key,
              )
              .toList();
          if (pages.isEmpty) {
            _selected = null;
            return Text('No loaded page in view'.tl);
          }
          if (!pages.any((entry) => entry.key == _selected)) _selected = null;
          final selected = pages.firstWhere(
            (e) => e.key == _selected,
            orElse: () => pages.first,
          );
          final page = selected.value;
          bool valid(MapEntry<EnhancementSlot, ComicImageState> entry) =>
              reader.eligibleForEnhancement(entry.value) &&
              reader.visibleEnhancements[entry.key] == entry.value &&
              entry.value.slot == entry.key &&
              entry.value.visibleInReader;
          final preset =
              ComicPreset.values
                  .where((v) => v.name == reader.readerSetting('srPreset'))
                  .firstOrNull ??
              ComicPreset.mangaLine;
          return ListenableBuilder(
            listenable: Listenable.merge([
              page.enhancementStatus,
              page.inferring,
              page.comparison,
            ]),
            builder: (context, _) {
              final status = page.enhancementStatus.value;
              final setup = const {
                EnhancementIssue.missingTool,
                EnhancementIssue.missingModel,
                EnhancementIssue.family,
                EnhancementIssue.preset,
                EnhancementIssue.paused,
                EnhancementIssue.process,
              }.contains(status.issue);
              Widget choice(EnhancementMode mode, String label) => ChoiceChip(
                selected: status.mode == mode,
                showCheckmark: false,
                onSelected: (_) {
                  if (!valid(selected)) {
                    setState(() => _selected = null);
                    return;
                  }
                  _selected = selected.key;
                  reader.automaticEnhancement.choose(page, mode);
                },
                label: Text(label),
              );
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (pages.length > 1)
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 4,
                      children: [
                        for (final candidate in pages)
                          TextButton(
                            key: ValueKey(candidate.key),
                            onPressed: () {
                              if (candidate.key != _selected &&
                                  valid(candidate)) {
                                page.compareAt(null);
                                setState(() => _selected = candidate.key);
                              }
                            },
                            child: Text(
                              enhancementPageLabel(candidate.key),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontWeight: candidate.key == selected.key
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                                decoration: candidate.key == selected.key
                                    ? TextDecoration.underline
                                    : null,
                              ),
                            ),
                          ),
                      ],
                    ),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 6,
                    children: [
                      choice(EnhancementMode.off, 'Original image'.tl),
                      choice(EnhancementMode.crisp, 'Crisp'.tl),
                      if (ExternalCliImageEnhancer.supported)
                        choice(EnhancementMode.ai2x, 'AI 2×'.tl),
                    ],
                  ),
                  Text(
                    _status(page),
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                  if (page.showingAi) ...[
                    TextButton.icon(
                      icon: const Icon(Icons.compare),
                      label: Text(
                        page.comparing
                            ? 'End comparison'.tl
                            : 'Slide to compare'.tl,
                      ),
                      onPressed: () {
                        if (valid(selected)) {
                          _selected = selected.key;
                          page.compareAt(page.comparing ? null : 0.5);
                        }
                      },
                    ),
                    if (page.comparing)
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: Row(
                          children: [
                            Text('Original image'.tl),
                            Expanded(
                              child: Slider(
                                value: page.comparison.value!,
                                onChanged: (v) {
                                  if (valid(selected)) page.compareAt(v);
                                },
                              ),
                            ),
                            Text('AI 2×'.tl),
                          ],
                        ),
                      ),
                  ],
                  if (status.issue == EnhancementIssue.unavailable ||
                      status.issue == EnhancementIssue.reloadFailed)
                    TextButton(
                      onPressed: () {
                        if (valid(selected)) {
                          page.reloadAndEnhance(preset, reader.enhancements);
                        }
                      },
                      child: Text('Reload this page and enhance'.tl),
                    ),
                  if (ExternalCliImageEnhancer.supported) ...[
                    if (setup) ...[
                      const WaifuSetup(),
                      TextButton(
                        onPressed: context.readerScaffold.openSetting,
                        child: Text('Configure AI tools'.tl),
                      ),
                    ],
                    Text(
                      'Original and Crisp apply only to this page.'.tl,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    TextButton.icon(
                      icon: const Icon(Icons.power_settings_new),
                      label: Text('Turn off automatic AI 2×'.tl),
                      onPressed: () {
                        appdata.settings.setActiveReaderSetting(
                          reader.cid,
                          reader.type.sourceKey,
                          'srEnabled',
                          false,
                        );
                        appdata.saveData();
                      },
                    ),
                  ],
                ],
              );
            },
          );
        },
      ),
    ),
  );
}

String enhancementPageLabel(EnhancementSlot slot) {
  final base = 'Ch. @chapter · P. @page'.tlParams({
    'chapter': slot.chapter ?? slot.eid,
    'page': slot.page,
  });
  final side = switch (slot.part) {
    GalleryImagePart.left => 'Left half'.tl,
    GalleryImagePart.right => 'Right half'.tl,
    GalleryImagePart.full => '',
  };
  return side.isEmpty ? base : '$base · $side';
}
