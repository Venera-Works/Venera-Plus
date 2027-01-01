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

  final double controlRadius = 12;
  final double coverRadius = 12;
  final double panelRadius = 16;

  @override
  ModernTheme copyWith() => this;

  @override
  ModernTheme lerp(ModernTheme? other, double t) => this;

  ChipThemeData chipTheme(ColorScheme colors) => ChipThemeData(
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(controlRadius),
    ),
    side: BorderSide(color: colors.outlineVariant),
    backgroundColor: colors.surfaceContainerLow,
    selectedColor: colors.primaryContainer,
    secondarySelectedColor: colors.primaryContainer,
    checkmarkColor: colors.onPrimaryContainer,
    deleteIconColor: colors.onSurfaceVariant,
  );

  ColorScheme colorScheme(ColorScheme source) {
    final dark = source.brightness == Brightness.dark;
    final panel = dark ? const Color(0xff1d2025) : Colors.white;
    return source.copyWith(
      surface: dark ? const Color(0xff131518) : const Color(0xfff7f8fa),
      surfaceContainerLowest: dark ? const Color(0xff101114) : Colors.white,
      surfaceContainerLow: panel,
      surfaceContainer: dark
          ? const Color(0xff282c32)
          : const Color(0xffeef0f4),
      surfaceContainerHigh: dark
          ? const Color(0xff30353b)
          : const Color(0xffe7ebf0),
      surfaceContainerHighest: dark
          ? const Color(0xff393f47)
          : const Color(0xffdfe4ea),
      onSurface: dark ? const Color(0xfff3f4f6) : const Color(0xff1a1e25),
      onSurfaceVariant: dark
          ? const Color(0xffa8b0bc)
          : const Color(0xff626b78),
      outlineVariant: dark ? const Color(0xff30353b) : const Color(0xffe3e6ea),
      primaryContainer: Color.lerp(panel, source.primaryContainer, 0.7),
      onPrimaryContainer: source.primary,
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
      textStyle: WidgetStatePropertyAll(
        button.textStyle?.resolve({})?.copyWith(fontWeight: FontWeight.w600),
      ),
    );
    return theme.copyWith(
      extensions: [...theme.extensions.values, this],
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
      dialogTheme: theme.dialogTheme.copyWith(
        backgroundColor: panel,
        surfaceTintColor: Colors.transparent,
        elevation: 2,
        shape: card.copyWith(side: BorderSide(color: colors.outlineVariant)),
      ),
      popupMenuTheme: theme.popupMenuTheme.copyWith(
        color: panel,
        elevation: 3,
        shape: control.copyWith(side: BorderSide(color: colors.outlineVariant)),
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
            top: Radius.circular(panelRadius + 4),
          ),
        ),
      ),
    );
  }
}
