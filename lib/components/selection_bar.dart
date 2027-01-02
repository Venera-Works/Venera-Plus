import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/context.dart';

double selectionBarHeight(BuildContext context) {
  final style = appbarTitleStyle(context);
  final height =
      MediaQuery.textScalerOf(context).scale(style.fontSize!) *
      (style.height ?? 1.3);
  return height > 52 ? height.ceilToDouble() : 52;
}

/// 工具栏只挂载当前模式，切换时不保留旧菜单、焦点或弹出层锚点。
Widget _enterMode(BuildContext context, bool selecting, Widget child) {
  if (AnimationPolicy.reduceMotionOf(context)) return child;
  return TweenAnimationBuilder<double>(
    key: ValueKey(selecting),
    tween: Tween(begin: 0.0, end: 1.0),
    duration: ModernTheme.switchPage,
    curve: ModernTheme.ease,
    builder: (context, progress, child) => Opacity(
      opacity: progress,
      child: Transform.translate(
        offset: Offset(0, (selecting ? 5 : -5) * (1 - progress)),
        child: child,
      ),
    ),
    child: child,
  );
}

Widget selectionBarTitle(
  BuildContext context,
  Widget title, {
  bool selecting = false,
}) {
  if (context.modernTheme == null) return title;
  return _enterMode(
    context,
    selecting,
    selecting
        ? DefaultTextStyle.merge(
            style: TextStyle(color: context.colorScheme.primary),
            child: title,
          )
        : title,
  );
}

List<Widget> selectionBarActions(
  BuildContext context,
  List<Widget> actions, {
  bool selecting = false,
}) {
  if (context.modernTheme == null || actions.isEmpty) return actions;
  final colors = context.colorScheme;
  return [
    _enterMode(
      context,
      selecting,
      Material(
        color: selecting ? colors.primaryContainer : colors.surfaceContainer,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final action in actions)
              SizedBox.square(
                dimension: kMinInteractiveDimension,
                child: action,
              ),
          ],
        ),
      ),
    ),
  ];
}
