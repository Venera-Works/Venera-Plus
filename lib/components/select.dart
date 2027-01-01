import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

import 'consts.dart';
import 'gesture.dart';

class Select extends StatelessWidget {
  const Select({
    super.key,
    required this.current,
    required this.values,
    this.onTap,
    this.minWidth,
    this.selectedIndex,
    this.title,
    this.compact = false,
  });

  final String? current;

  final List<String> values;

  final void Function(int index)? onTap;

  final double? minWidth;

  /// 已知实际索引时，可用它区分同名选项。
  final int? selectedIndex;

  /// 提供标题时整行可点，右侧选项只负责显示和定位。
  final Widget? title;
  final bool compact;

  static const _maxMenuWidth = 280.0;

  Future<void> _showOptions(BuildContext context) async {
    final renderBox = context.findRenderObject() as RenderBox;
    final navigator = Navigator.of(context, rootNavigator: true);
    final overlay = navigator.overlay!.context.findRenderObject() as RenderBox;
    final size = renderBox.size;
    final screenSize = overlay.size;
    Rect anchorFor() {
      final bounds = MatrixUtils.transformRect(
        renderBox.getTransformTo(overlay),
        Offset.zero & renderBox.size,
      );
      return bounds.translate(0, bounds.height + 2);
    }

    var anchor = anchorFor();
    final maxWidth = math.max(
      0.0,
      math.min(_maxMenuWidth, screenSize.width - 32),
    );
    final currentLabel = current;
    final currentIndex =
        selectedIndex ??
        (currentLabel == null ? null : values.indexOf(currentLabel));
    final colors = context.colorScheme;
    final modern = context.modernTheme;

    final value = await showMenu<int>(
      context: context,
      useRootNavigator: true,
      popUpAnimationStyle:
          (modern == null
              ? AnimationPolicy.disabledOf(context)
              : AnimationPolicy.reduceMotionOf(context))
          ? AnimationStyle.noAnimation
          : null,
      elevation: AnimationPolicy.disabledOf(context) ? 0 : 3,
      color: modern == null ? colors.surfaceContainerHigh : null,
      shape: modern == null
          ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))
          : null,
      clipBehavior: Clip.antiAlias,
      constraints: BoxConstraints(
        minWidth: math.min(maxWidth, math.max(size.width, 136.0)),
        maxWidth: maxWidth,
        maxHeight: math.min(360.0, screenSize.height * 0.6),
      ),
      positionBuilder: (_, constraints) {
        // 窗口调整时跟随行尾。主题切换可能在菜单退场前卸载原控件。
        if (renderBox.attached && overlay.attached) {
          anchor = anchorFor();
        }
        return RelativeRect.fromRect(anchor, Offset.zero & constraints.biggest);
      },
      initialValue: currentIndex,
      items: [
        for (var index = 0; index < values.length; index++)
          PopupMenuItem<int>(
            height: App.isMobile ? 46 : 40,
            value: index,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    values[index],
                    style: index == currentIndex
                        ? TextStyle(color: colors.primary)
                        : null,
                  ),
                ),
                if (index == currentIndex) ...[
                  const SizedBox(width: 8),
                  Icon(Icons.check, size: 18, color: colors.primary),
                ],
              ],
            ),
          ),
      ],
    );
    if (value != null && context.mounted) onTap?.call(value);
  }

  @override
  Widget build(BuildContext context) {
    if (title != null) return _SelectTile(selector: this);
    return _buildControl(context);
  }

  Widget _buildControl(BuildContext context) {
    final modern = context.modernTheme;
    final borderRadius = BorderRadius.circular(modern?.controlRadius ?? 8);
    final minimumWidth = minWidth ?? 0.0;
    final maxWidth = math.max(
      minimumWidth,
      math.min(_maxMenuWidth, context.width / 2),
    );
    final label =
        Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                current ?? ' ',
                style: modern == null
                    ? ts.s14
                    : ts.s14.withColor(context.colorScheme.onSurfaceVariant),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              modern == null
                  ? Icons.arrow_drop_down
                  : Icons.keyboard_arrow_down,
              size: modern == null ? null : 20,
              color: modern == null
                  ? context.colorScheme.primary
                  : context.colorScheme.onSurfaceVariant,
            ),
          ],
        ).padding(
          modern == null
              ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6)
              : const EdgeInsets.fromLTRB(10, 10, 2, 10),
        );
    return Container(
      constraints: BoxConstraints(minWidth: minimumWidth, maxWidth: maxWidth),
      decoration: BoxDecoration(
        border: modern == null
            ? Border.all(color: context.colorScheme.outlineVariant)
            : null,
        borderRadius: borderRadius,
      ),
      child: title != null
          ? label
          : ClickInkWell(
              borderRadius: borderRadius,
              onTap: values.isEmpty ? null : () => _showOptions(context),
              child: label,
            ),
    );
  }
}

class _SelectTile extends StatefulWidget {
  const _SelectTile({required this.selector});

  final Select selector;

  @override
  State<_SelectTile> createState() => _SelectTileState();
}

class _SelectTileState extends State<_SelectTile> {
  final _anchor = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final selector = widget.selector;
    final enabled = selector.values.isNotEmpty && selector.onTap != null;
    final compact = selector.compact;
    final tile = ListTile(
      enabled: enabled,
      onTap: enabled
          ? () => selector._showOptions(_anchor.currentContext!)
          : null,
      title: modern
          ? OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              overflowAlignment: OverflowBarAlignment.end,
              spacing: 12,
              children: [
                selector.title!,
                AnimatedSwitcher(
                  duration: AnimationPolicy.durationOf(
                    context,
                    ModernTheme.feedback,
                  ),
                  child: Text(
                    selector.current ?? '',
                    key: ValueKey(selector.current),
                    style: Theme.of(context).listTileTheme.subtitleTextStyle,
                    textAlign: TextAlign.end,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            )
          : selector.title,
      subtitle: compact && !modern ? Text(selector.current ?? '') : null,
      horizontalTitleGap: modern ? 8 : null,
      trailing: SizedBox(
        key: _anchor,
        child: modern
            ? const Icon(Icons.keyboard_arrow_down, size: 20)
            : compact
            ? const Icon(Icons.arrow_drop_down)
            : selector._buildControl(context),
      ),
    );
    return modern && enabled ? ModernPress(child: tile) : tile;
  }
}

class FilterChipFixedWidth extends StatefulWidget {
  const FilterChipFixedWidth({
    required this.label,
    required this.selected,
    required this.onSelected,
    super.key,
  });

  final Widget label;

  final bool selected;

  final void Function(bool) onSelected;

  @override
  State<FilterChipFixedWidth> createState() => _FilterChipFixedWidthState();
}

class _FilterChipFixedWidthState extends State<FilterChipFixedWidth> {
  bool get selected => widget.selected;

  double? labelWidth;

  double? labelHeight;

  var key = GlobalKey();

  @override
  void initState() {
    Future.microtask(measureSize);
    super.initState();
  }

  void measureSize() {
    final RenderBox renderBox =
        key.currentContext!.findRenderObject() as RenderBox;
    labelWidth = renderBox.size.width;
    labelHeight = renderBox.size.height;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    final borderRadius = BorderRadius.circular(modern?.controlRadius ?? 8);
    final labelStyle = Theme.of(context).textTheme.labelLarge;
    return Material(
      textStyle: modern != null && selected
          ? labelStyle?.copyWith(color: colors.primary)
          : labelStyle,
      child: ClickInkWell(
        onTap: () => widget.onSelected(true),
        borderRadius: borderRadius,
        child: AnimatedContainer(
          duration: AnimationPolicy.durationOf(context, fastAnimationDuration),
          decoration: BoxDecoration(
            border: Border.all(
              color: modern == null
                  ? colors.outline
                  : selected
                  ? colors.primaryContainer
                  : colors.outlineVariant,
            ),
            borderRadius: borderRadius,
            color: selected ? colors.primaryContainer : null,
          ),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          child: labelWidth == null ? firstBuild() : buildContent(),
        ),
      ),
    );
  }

  Widget firstBuild() {
    return Center(
      child: SizedBox(key: key, child: widget.label),
    );
  }

  Widget buildContent() {
    const iconSize = 18.0;
    const gap = 4.0;
    return SizedBox(
      width: iconSize + labelWidth! + gap,
      height: math.max(iconSize, labelHeight!),
      child: Stack(
        children: [
          AnimatedPositioned(
            duration: AnimationPolicy.durationOf(
              context,
              fastAnimationDuration,
            ),
            left: selected ? (iconSize + gap) : (iconSize + gap) / 2,
            child: widget.label,
          ),
          if (selected)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              right: labelWidth! + gap,
              child: const AnimatedCheckIcon(size: iconSize).toCenter(),
            ),
        ],
      ),
    );
  }
}

class AnimatedCheckWidget extends AnimatedWidget {
  const AnimatedCheckWidget({
    super.key,
    required Animation<double> animation,
    this.size,
  }) : super(listenable: animation);

  final double? size;

  @override
  Widget build(BuildContext context) {
    var iconSize = size ?? IconTheme.of(context).size ?? 25;
    final animation = listenable as Animation<double>;
    return SizedBox(
      width: iconSize,
      height: iconSize,
      child: Align(
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: animation.value,
          child: ClipRRect(
            child: Icon(
              Icons.check,
              size: iconSize,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

class AnimatedCheckIcon extends StatefulWidget {
  const AnimatedCheckIcon({this.size, super.key});

  final double? size;

  @override
  State<AnimatedCheckIcon> createState() => _AnimatedCheckIconState();
}

class _AnimatedCheckIconState extends State<AnimatedCheckIcon>
    with SingleTickerProviderStateMixin {
  late Animation<double> animation;
  late AnimationController controller;

  @override
  void initState() {
    controller = AnimationController(
      vsync: this,
      duration: fastAnimationDuration,
    );
    animation = Tween<double>(begin: 0, end: 1).animate(controller)
      ..addListener(() {
        setState(() {});
      });
    controller.forward();
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AnimationPolicy.disabledOf(context)) controller.value = 1;
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedCheckWidget(animation: animation, size: widget.size);
  }
}

class OptionChip extends StatelessWidget {
  const OptionChip({
    super.key,
    required this.text,
    required this.isSelected,
    required this.onTap,
  });

  final String text;

  final bool isSelected;

  final void Function() onTap;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    final radius = BorderRadius.circular(modern == null ? 8 : 22);
    final selectedColor = modern == null
        ? colors.secondaryContainer
        : colors.primaryContainer;
    Widget label = Text(
      text,
      style: modern != null && isSelected
          ? TextStyle(
              color: colors.onPrimaryContainer,
              fontWeight: FontWeight.w600,
            )
          : null,
    ).padding(const EdgeInsets.symmetric(horizontal: 16, vertical: 6));
    if (modern != null) {
      label = Semantics(
        button: true,
        selected: isSelected,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 44),
          child: Center(widthFactor: 1, heightFactor: 1, child: label),
        ),
      );
    }
    final chip = AnimatedContainer(
      duration: AnimationPolicy.durationOf(context, fastAnimationDuration),
      decoration: BoxDecoration(
        color: isSelected
            ? selectedColor
            : modern == null
            ? colors.surface
            : colors.surfaceContainer,
        border: modern == null || AnimationPolicy.disabledOf(context)
            ? Border.all(color: isSelected ? selectedColor : colors.outline)
            : null,
        borderRadius: radius,
      ),
      child: Material(
        color: Colors.transparent,
        child: ClickInkWell(borderRadius: radius, onTap: onTap, child: label),
      ),
    );
    return modern == null ? chip : ModernPress(child: chip);
  }
}
