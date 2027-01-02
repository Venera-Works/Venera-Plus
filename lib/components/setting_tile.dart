import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

/// 动态行保持原来的位置和展开动画，分隔线只出现在两个可见选项之间。
class SettingsRows extends StatelessWidget {
  const SettingsRows({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (context.modernTheme == null) {
      return Column(mainAxisSize: MainAxisSize.min, children: children);
    }
    final divider = Divider(
      height: 1,
      thickness: 1,
      indent: 16,
      endIndent: 16,
      color: context.colorScheme.outlineVariant.withValues(alpha: .65),
    );
    final rows = <Widget>[];
    var hasVisibleRow = false;
    for (final row in children) {
      final visible = row is! AnimatedVisibility || row.visible;
      if (rows.isNotEmpty) {
        rows.add(hasVisibleRow && visible ? divider : const SizedBox.shrink());
      }
      rows.add(
        row is ListTile && row.enabled && row.onTap != null
            ? ModernPress(child: row)
            : row,
      );
      hasVisibleRow |= visible;
    }
    return Column(mainAxisSize: MainAxisSize.min, children: rows);
  }
}

class SettingTitle extends StatelessWidget {
  const SettingTitle({super.key, required this.title, this.help});

  final String title;
  final String? help;

  @override
  Widget build(BuildContext context) {
    final label = Text(title);
    final description = help;
    if (description == null) return label;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: label),
        const SizedBox(width: 4),
        SettingHelpButton(help: description),
      ],
    );
  }
}

class SettingHelpButton extends StatelessWidget {
  const SettingHelpButton({super.key, required this.help});

  final String help;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      child: Button.icon(
        size: 18,
        icon: const Icon(Icons.help_outline),
        tooltip: 'Help'.tl,
        onPressed: () {
          showDialog<void>(
            context: context,
            animationStyle: AnimationPolicy.disabledOf(context)
                ? AnimationStyle.noAnimation
                : null,
            builder: (context) => ContentDialog(
              title: 'Help'.tl,
              content: Text(
                help,
              ).paddingHorizontal(16).fixWidth(double.infinity),
              actions: [
                FilledButton(
                  style: actionButtonStyle,
                  onPressed: context.pop,
                  child: Text('OK'.tl),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class SettingSwitchTile extends StatelessWidget {
  const SettingSwitchTile({
    super.key,
    required this.title,
    this.help,
    required this.value,
    required this.onChanged,
    this.contentPadding,
    this.adaptive = false,
  });

  final String title;
  final String? help;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry? contentPadding;
  final bool adaptive;

  @override
  Widget build(BuildContext context) {
    final onChanged = this.onChanged;
    final buildSwitch = adaptive ? Switch.adaptive : Switch.new;

    // 标题里的问号和整行的开关操作需要各自可访问。
    return ListTile(
      contentPadding: contentPadding,
      enabled: onChanged != null,
      title: SettingTitle(title: title, help: help),
      trailing: ExcludeFocus(
        child: buildSwitch(
          key: AnimationPolicy.disabledOf(context) ? ValueKey(value) : null,
          value: value,
          onChanged: onChanged,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
      onTap: onChanged == null ? null : () => onChanged(!value),
    );
  }
}
