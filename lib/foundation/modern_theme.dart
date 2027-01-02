import 'package:flutter/material.dart';

/// 将边框保留在默认 border 上，允许搜索框等控件显式指定 InputBorder.none。
InputBorder appInputBorder(ColorScheme colors, {double radius = 10}) {
  return WidgetStateInputBorder.resolveWith((states) {
    final focused = states.contains(WidgetState.focused);
    final color = switch (states) {
      _ when states.contains(WidgetState.disabled) =>
        colors.onSurface.withValues(alpha: 0.12),
      _ when states.contains(WidgetState.error) => colors.error,
      _ when focused => colors.primary,
      _ => colors.outlineVariant,
    };
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(radius),
      borderSide: BorderSide(color: color, width: focused ? 2 : 1),
    );
  });
}

/// 只在现代风格下挂载。组件从当前主题取色，跟随明暗模式和墨水屏灰阶。
class ModernTheme extends ThemeExtension<ModernTheme> {
  const ModernTheme();

  static ModernTheme? forStyle(Object? interfaceStyle) =>
      interfaceStyle == 'modern' ? const ModernTheme() : null;

  final double controlRadius = 14;
  final double coverRadius = 12;
  final double panelRadius = 20;
  final double sheetRadius = 28;

  static const pressedScale = 0.98;
  // 只清除按压遮罩，其余状态继续使用控件的悬停和键盘焦点颜色。
  final buttonOverlay = const WidgetStateProperty<Color?>.fromMap({
    WidgetState.pressed: Colors.transparent,
  });

  static const press = Duration(milliseconds: 90);
  static const feedback = Duration(milliseconds: 160);
  static const switchPage = Duration(milliseconds: 210);
  static const selection = Duration(milliseconds: 260);
  static const sheet = Duration(milliseconds: 300);
  static const ease = Curves.easeOutCubic;
  static const settle = Cubic(0.22, 1, 0.36, 1);

  static Widget _buttonContent(
    BuildContext context,
    Set<WidgetState> states,
    Widget? child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child!;
    final held = states.contains(WidgetState.pressed);
    return AnimatedScale(
      scale: held ? pressedScale : 1,
      duration: held ? press : feedback,
      curve: ease,
      child: child,
    );
  }

  // 滑块负责选中动效。按钮只切换前景色，40 高的可见区域外保留 48 的点击区。
  ButtonStyle segmentStyle(
    BuildContext context, {
    required bool selected,
    double minWidth = 0,
    double horizontalPadding = 4,
  }) {
    final theme = Theme.of(context);
    return ButtonStyle(
      shape: const WidgetStatePropertyAll(StadiumBorder()),
      minimumSize: WidgetStatePropertyAll(Size(minWidth, 40)),
      tapTargetSize: MaterialTapTargetSize.padded,
      visualDensity: VisualDensity.standard,
      textStyle: WidgetStatePropertyAll(theme.textTheme.labelLarge),
      padding: WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: horizontalPadding),
      ),
      foregroundBuilder: (_, _, child) => child!,
      foregroundColor: WidgetStatePropertyAll(
        selected
            ? theme.colorScheme.onPrimaryContainer
            : theme.colorScheme.onSurfaceVariant,
      ),
      animationDuration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : feedback,
    );
  }

  @override
  ModernTheme copyWith() => this;

  @override
  ModernTheme lerp(ModernTheme? other, double t) => this;

  ChipThemeData chipTheme(ColorScheme colors) => ChipThemeData(
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(controlRadius),
    ),
    side: BorderSide.none,
    backgroundColor: colors.surfaceContainer,
    selectedColor: colors.primaryContainer,
    secondarySelectedColor: colors.primaryContainer,
    checkmarkColor: colors.onPrimaryContainer,
    deleteIconColor: colors.onSurfaceVariant,
  );

  ColorScheme colorScheme(ColorScheme source) {
    final dark = source.brightness == Brightness.dark;
    // 页面和内嵌控件跟随主题色轻微着色，保留中性的内容底板。
    Color tone(int light, int night, double amount) => Color.alphaBlend(
      source.primary.withValues(alpha: amount),
      Color(dark ? night : light),
    );
    final panel = dark ? tone(0xffffffff, 0xff202123, 0.018) : Colors.white;
    return source.copyWith(
      surface: tone(0xfff9f9fa, 0xff121315, 0.032),
      surfaceContainerLowest: dark ? const Color(0xff101114) : Colors.white,
      surfaceContainerLow: panel,
      surfaceContainer: tone(0xfff2f3f5, 0xff292a2d, 0.042),
      surfaceContainerHigh: tone(0xffecedf0, 0xff313236, 0.055),
      surfaceContainerHighest: tone(0xffe5e6e9, 0xff383a3e, 0.07),
      onSurface: dark ? const Color(0xfff3f4f6) : const Color(0xff1a1e25),
      onSurfaceVariant: dark
          ? const Color(0xffa8b0bc)
          : const Color(0xff626b78),
      outlineVariant: tone(0xffe1e2e6, 0xff393a3d, 0.05),
      primaryContainer: Color.lerp(panel, source.primaryContainer, 0.78),
      onPrimaryContainer: Color.lerp(source.primary, source.onSurface, 0.16),
    );
  }

  ThemeData apply(ThemeData theme) {
    final colors = theme.colorScheme;
    final panel = colors.surfaceContainerLow;
    final text = theme.textTheme;
    final control = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(controlRadius),
    );
    final card = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(panelRadius),
    );
    final button = theme.filledButtonTheme.style ?? const ButtonStyle();
    final style = button.copyWith(
      shape: WidgetStatePropertyAll(control),
      overlayColor: buttonOverlay,
      foregroundBuilder: _buttonContent,
      animationDuration: feedback,
      textStyle: WidgetStatePropertyAll(
        button.textStyle?.resolve({})?.copyWith(fontWeight: FontWeight.w600),
      ),
    );
    return theme.copyWith(
      extensions: [...theme.extensions.values, this],
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      cardColor: panel,
      dividerColor: colors.outlineVariant,
      chipTheme: chipTheme(colors),
      textTheme: text.copyWith(
        titleLarge: text.titleLarge?.copyWith(
          fontSize: 22,
          fontWeight: FontWeight.w700,
        ),
        titleMedium: text.titleMedium?.copyWith(
          fontSize: 17,
          fontWeight: FontWeight.w600,
        ),
        titleSmall: text.titleSmall?.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
        labelLarge: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
      ),
      cardTheme: theme.cardTheme.copyWith(
        color: panel,
        shape: card,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
      listTileTheme: theme.listTileTheme.copyWith(
        shape: control,
        titleTextStyle: text.bodyLarge?.copyWith(
          fontSize: 15,
          fontWeight: FontWeight.w500,
        ),
        subtitleTextStyle: text.bodyMedium?.copyWith(
          color: colors.onSurfaceVariant,
        ),
      ),
      inputDecorationTheme: theme.inputDecorationTheme.copyWith(
        filled: true,
        fillColor: colors.surfaceContainer,
        border: appInputBorder(colors, radius: controlRadius),
      ),
      filledButtonTheme: FilledButtonThemeData(style: style),
      outlinedButtonTheme: OutlinedButtonThemeData(style: style),
      textButtonTheme: TextButtonThemeData(style: style),
      elevatedButtonTheme: ElevatedButtonThemeData(style: style),
      iconButtonTheme: IconButtonThemeData(
        style: (theme.iconButtonTheme.style ?? const ButtonStyle()).copyWith(
          shape: const WidgetStatePropertyAll(CircleBorder()),
          overlayColor: buttonOverlay,
          foregroundBuilder: _buttonContent,
          animationDuration: feedback,
        ),
      ),
      switchTheme: theme.switchTheme.copyWith(overlayColor: buttonOverlay),
      checkboxTheme: theme.checkboxTheme.copyWith(overlayColor: buttonOverlay),
      radioTheme: theme.radioTheme.copyWith(overlayColor: buttonOverlay),
      floatingActionButtonTheme: theme.floatingActionButtonTheme.copyWith(
        highlightElevation: theme.floatingActionButtonTheme.elevation ?? 6,
        splashColor: Colors.transparent,
      ),
      menuButtonTheme: MenuButtonThemeData(
        style: ButtonStyle(overlayColor: buttonOverlay),
      ),
      dialogTheme: theme.dialogTheme.copyWith(
        backgroundColor: panel,
        surfaceTintColor: Colors.transparent,
        elevation: 2,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      ),
      popupMenuTheme: theme.popupMenuTheme.copyWith(
        color: panel,
        elevation: 3,
        shape: control,
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          shape: WidgetStatePropertyAll(control),
          backgroundColor: WidgetStatePropertyAll(panel),
          surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
          elevation: const WidgetStatePropertyAll(3),
        ),
      ),
      bottomSheetTheme: theme.bottomSheetTheme.copyWith(
        backgroundColor: panel,
        modalBackgroundColor: panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(sheetRadius),
          ),
        ),
      ),
    );
  }
}
