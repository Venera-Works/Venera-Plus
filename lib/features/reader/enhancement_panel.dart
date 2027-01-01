import 'package:flutter/material.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/features/settings/enhancement.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'gallery_page_plan.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'comic_image.dart';
import 'reader_page.dart';

String _reason(EnhancementIssue issue, EnhancementMode mode) => switch (issue) {
  EnhancementIssue.invalid => 'Invalid or unsupported image'.tl,
  EnhancementIssue.animated => 'Animated image skipped'.tl,
  EnhancementIssue.tooLarge => 'Output exceeds the image size limit'.tl,
  EnhancementIssue.unsupported =>
    'This enhancement engine is unavailable on this device.'.tl,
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
  EnhancementIssue.process when mode == EnhancementMode.crisp =>
    'Invalid enhancement result'.tl,
  EnhancementIssue.process =>
    SrEngines.builtIn.contains(SrEngines.selected)
        ? 'Built-in enhancement failed. Try another engine.'.tl
        : 'Enhancement failed. Check the tool and GPU.'.tl,
  EnhancementIssue.output => 'Invalid enhancement result'.tl,
  EnhancementIssue.paused =>
    'Backend paused after 3 failures. Update settings or reopen the reader.'.tl,
  EnhancementIssue.unavailable => 'Source bytes were released'.tl,
  EnhancementIssue.canceled => 'Enhancement canceled'.tl,
};

String enhancementStatusText(ComicImageState page) {
  final state = page.enhancementStatus.value;
  if (page.enhancementDeferred.value && state.issue == null) {
    return 'Original fits the screen. Zoom in or choose AI 2×.'.tl;
  }
  final size = state.size;
  if (state.busy) {
    if (state.mode == EnhancementMode.crisp) return 'Enhancing page…'.tl;
    final phase = page.inferring.value
        ? 'AI 2× · Running inference…'.tl
        : 'AI 2× · Preparing…'.tl;
    return '$phase · ${SrEngines.name(SrEngines.selected)}';
  }
  final reason = state.issue == null
      ? null
      : _reason(state.issue!, page.retryMode);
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
    return [
      'Original image'.tl,
      if (page.retryMode == EnhancementMode.ai2x)
        SrEngines.name(SrEngines.selected),
      action,
      reason,
    ].join(' · ');
  }
  final engine = page.enhancementEngine;
  final quality = SrQuality.labels[page.enhancementQuality];
  // 调度器已按原始像素和倍率校验输出，逆算可避开阅读器缩略解码尺寸和半页裁切。
  final output = '${size.width} × ${size.height}';
  final input =
      '${size.width ~/ state.mode.scale} × ${size.height ~/ state.mode.scale}';
  final cost = state.cached ? 'Cached result'.tl : '${state.ms} ms';
  return [
    if (page.showingAi) ...[
      page.comparing ? 'Slide to compare'.tl : 'AI 2× displayed'.tl,
      if (engine != null) SrEngines.name(engine),
      if (quality != null) quality.tl,
      '$input → $output',
    ] else ...[
      'Crisp'.tl,
      output,
    ],
    cost,
    ?reason,
  ].join(' · ');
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
            page.enhancementDeferred,
            page.inferring,
          ]),
          builder: (context, _) => FilledButton.tonalIcon(
            onPressed: onOpen,
            icon: const Icon(Icons.auto_fix_high_outlined, size: 18),
            label: Text(
              enhancementStatusText(page),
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
  const EnhancementPanel({
    super.key,
    required this.changes,
    this.initialSelection,
  });
  final Listenable changes;
  final EnhancementSlot? initialSelection;

  @override
  State<EnhancementPanel> createState() => _EnhancementPanelState();
}

class _EnhancementPanelState extends State<EnhancementPanel> {
  late EnhancementSlot? _selected = widget.initialSelection;
  bool _showDetails = false;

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
          final quality = reader.automaticEnhancement.quality;
          return ListenableBuilder(
            listenable: Listenable.merge([
              page.enhancementStatus,
              page.enhancementDeferred,
              page.inferring,
              page.comparison,
            ]),
            builder: (context, _) {
              final status = page.enhancementStatus.value;
              final external =
                  ExternalCliImageEnhancer.supported &&
                  !SrEngines.builtIn.contains(SrEngines.selected);
              final setup =
                  page.retryMode == EnhancementMode.ai2x &&
                  const {
                    EnhancementIssue.unsupported,
                    EnhancementIssue.missingTool,
                    EnhancementIssue.missingModel,
                    EnhancementIssue.family,
                    EnhancementIssue.preset,
                    EnhancementIssue.paused,
                    EnhancementIssue.process,
                    EnhancementIssue.hung,
                    EnhancementIssue.timeout,
                    EnhancementIssue.output,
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
                  _showDetails = false;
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
                                page.holdOriginal(false);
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
                      choice(EnhancementMode.ai2x, 'AI 2×'.tl),
                      IconButton(
                        tooltip: 'Built-in upscaling models'.tl,
                        icon: const Icon(Icons.tune),
                        onPressed: () => showPopUpWidget<void>(
                          context,
                          const BuiltInModelPicker(),
                        ),
                      ),
                    ],
                  ),
                  Text(
                    enhancementStatusText(page),
                    style: Theme.of(context).textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                  if (page.showingAi) ...[
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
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
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            key: ObjectKey(page),
                            behavior: HitTestBehavior.opaque,
                            onTapDown: (_) {
                              if (valid(selected)) {
                                _selected = selected.key;
                                page.holdOriginal(true);
                              }
                            },
                            onTapUp: (_) => page.holdOriginal(false),
                            onTapCancel: () => page.holdOriginal(false),
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(
                                'Hold to view original'.tl,
                                style: Theme.of(context).textTheme.labelLarge
                                    ?.copyWith(
                                      color: Theme.of(
                                        context,
                                      ).colorScheme.primary,
                                    ),
                              ),
                            ),
                          ),
                        ),
                        TextButton.icon(
                          icon: Icon(
                            _showDetails ? Icons.zoom_out : Icons.zoom_in,
                          ),
                          label: Text('Compare details'.tl),
                          onPressed: () {
                            if (!valid(selected)) return;
                            _selected = selected.key;
                            setState(() => _showDetails = !_showDetails);
                          },
                        ),
                      ],
                    ),
                    if (_showDetails)
                      EnhancementDetails(key: ObjectKey(page), page: page),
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
                          page.reloadAndEnhance(
                            quality.preset,
                            reader.enhancements,
                          );
                        }
                      },
                      child: Text('Reload this page and enhance'.tl),
                    )
                  else if (const {
                    EnhancementIssue.sourceBudget,
                    EnhancementIssue.texture,
                    EnhancementIssue.timeout,
                    EnhancementIssue.process,
                    EnhancementIssue.output,
                    EnhancementIssue.canceled,
                  }.contains(status.issue))
                    TextButton(
                      onPressed: () {
                        if (valid(selected)) {
                          reader.automaticEnhancement.choose(
                            page,
                            page.retryMode,
                          );
                        }
                      },
                      child: Text('Retry'.tl),
                    ),
                  if (setup) ...[
                    if (external)
                      WaifuSetup(
                        preset: quality.preset,
                        family: quality.packageFamily,
                        waifuFamily: quality.waifuPackageFamily,
                      ),
                    TextButton(
                      onPressed: context.readerScaffold.openSetting,
                      child: Text(
                        external ? 'Configure AI tools'.tl : 'Settings'.tl,
                      ),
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
