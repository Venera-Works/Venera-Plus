import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/animation_policy.dart';

import 'app_page_route.dart';
import 'modern_theme.dart';

export 'modern_theme.dart' show ModernTheme;

void Function(BuildContext context, String message)? _showMessageHandler;

void registerShowMessageHandler(
  void Function(BuildContext context, String message) handler,
) {
  _showMessageHandler = handler;
}

extension Navigation on BuildContext {
  void pop<T>([T? result]) {
    if (mounted) {
      Navigator.of(this).pop(result);
    }
  }

  bool canPop() {
    return Navigator.of(this).canPop();
  }

  Future<T?> to<T>(
    Widget Function() builder, {
    bool animatePreviousPage = true,
    bool Function()? animationsDisabled,
  }) {
    final policy = AnimationPolicy.maybeOf(this);
    return Navigator.of(this).push<T>(
      AppPageRoute(
        builder: (context) =>
            policy?.wrapNavigation(context, builder()) ?? builder(),
        animationsDisabled: animationsDisabled ?? policy?.animationsDisabled,
        animatePreviousPage: animatePreviousPage,
      ),
    );
  }

  Future<void> toReplacement<T>(Widget Function() builder) {
    final policy = AnimationPolicy.maybeOf(this);
    return Navigator.of(this).pushReplacement(
      AppPageRoute(
        builder: (context) =>
            policy?.wrapNavigation(context, builder()) ?? builder(),
        animationsDisabled: policy?.animationsDisabled,
      ),
    );
  }

  double get width => MediaQuery.sizeOf(this).width;

  double get height => MediaQuery.sizeOf(this).height;

  EdgeInsets get padding => MediaQuery.paddingOf(this);

  EdgeInsets get viewInsets => MediaQuery.viewInsetsOf(this);

  ColorScheme get colorScheme => Theme.of(this).colorScheme;

  ModernTheme? get modernTheme => Theme.of(this).extension<ModernTheme>();

  Brightness get brightness => Theme.of(this).brightness;

  bool get isDarkMode => brightness == Brightness.dark;

  void showMessage({required String message}) {
    _showMessageHandler?.call(this, message);
  }

  Color useBackgroundColor(MaterialColor color) {
    return color[brightness == Brightness.light ? 100 : 800]!;
  }

  Color useTextColor(MaterialColor color) {
    return color[brightness == Brightness.light ? 800 : 100]!;
  }
}
