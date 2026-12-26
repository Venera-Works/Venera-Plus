import 'package:flutter/material.dart';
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
    'Choose a trusted executable in Reader settings'.tl,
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
            listenable: page.enhancementStatus,
            builder: (context, _) {
              final status = page.enhancementStatus.value;
              final size = status.size;
              final cachedLabel = 'Cached result'.tl;
              final label = status.issue != null
                  ? _reason(status.issue!)
                  : status.busy
                  ? 'Enhancing page…'.tl
                  : size == null
                  ? 'Original image'.tl
                  : '${size.width} × ${size.height} · ${status.cached ? cachedLabel : '${status.ms} ms'}';
              Widget choice(EnhancementMode mode, String label) => ChoiceChip(
                selected: status.mode == mode,
                showCheckmark: false,
                onSelected: (_) {
                  if (!valid(selected)) {
                    setState(() => _selected = null);
                    return;
                  }
                  page.enhance(mode, preset, reader.enhancements);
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
                  Text(
                    label,
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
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
