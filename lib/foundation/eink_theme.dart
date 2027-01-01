import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'modern_theme.dart';

final _themes = Expando<ThemeData>('eInkThemes');

/// Applies a neutral UI palette without changing image pixels or saved colors.
ThemeData eInkTheme(ThemeData theme) {
  final cached = _themes[theme];
  if (cached != null) return cached;
  final source = theme.colorScheme;
  final colors = source.copyWith(
    primary: _gray(source.primary),
    onPrimary: _gray(source.onPrimary),
    primaryContainer: _gray(source.primaryContainer),
    onPrimaryContainer: _gray(source.onPrimaryContainer),
    primaryFixed: _gray(source.primaryFixed),
    primaryFixedDim: _gray(source.primaryFixedDim),
    onPrimaryFixed: _gray(source.onPrimaryFixed),
    onPrimaryFixedVariant: _gray(source.onPrimaryFixedVariant),
    secondary: _gray(source.secondary),
    onSecondary: _gray(source.onSecondary),
    secondaryContainer: _gray(source.secondaryContainer),
    onSecondaryContainer: _gray(source.onSecondaryContainer),
    secondaryFixed: _gray(source.secondaryFixed),
    secondaryFixedDim: _gray(source.secondaryFixedDim),
    onSecondaryFixed: _gray(source.onSecondaryFixed),
    onSecondaryFixedVariant: _gray(source.onSecondaryFixedVariant),
    tertiary: _gray(source.tertiary),
    onTertiary: _gray(source.onTertiary),
    tertiaryContainer: _gray(source.tertiaryContainer),
    onTertiaryContainer: _gray(source.onTertiaryContainer),
    tertiaryFixed: _gray(source.tertiaryFixed),
    tertiaryFixedDim: _gray(source.tertiaryFixedDim),
    onTertiaryFixed: _gray(source.onTertiaryFixed),
    onTertiaryFixedVariant: _gray(source.onTertiaryFixedVariant),
    error: _gray(source.error),
    onError: _gray(source.onError),
    errorContainer: _gray(source.errorContainer),
    onErrorContainer: _gray(source.onErrorContainer),
    surface: _gray(source.surface),
    onSurface: _gray(source.onSurface),
    surfaceDim: _gray(source.surfaceDim),
    surfaceBright: _gray(source.surfaceBright),
    surfaceContainerLowest: _gray(source.surfaceContainerLowest),
    surfaceContainerLow: _gray(source.surfaceContainerLow),
    surfaceContainer: _gray(source.surfaceContainer),
    surfaceContainerHigh: _gray(source.surfaceContainerHigh),
    surfaceContainerHighest: _gray(source.surfaceContainerHighest),
    onSurfaceVariant: _gray(source.onSurfaceVariant),
    outline: _gray(source.outline),
    outlineVariant: _gray(source.outlineVariant),
    shadow: _gray(source.shadow),
    scrim: _gray(source.scrim),
    inverseSurface: _gray(source.inverseSurface),
    onInverseSurface: _gray(source.onInverseSurface),
    inversePrimary: _gray(source.inversePrimary),
    surfaceTint: _gray(source.surfaceTint),
  );
  final dialogShape = theme.dialogTheme.shape;
  final dialogBorder = BorderSide(color: colors.outlineVariant);
  final modern = theme.extension<ModernTheme>();
  final result = theme.copyWith(
    colorScheme: colors,
    canvasColor: _gray(theme.canvasColor),
    cardColor: _gray(theme.cardColor),
    disabledColor: _gray(theme.disabledColor),
    dividerColor: _gray(theme.dividerColor),
    focusColor: Colors.transparent,
    highlightColor: Colors.transparent,
    hintColor: _gray(theme.hintColor),
    hoverColor: Colors.transparent,
    primaryColor: _gray(theme.primaryColor),
    primaryColorDark: _gray(theme.primaryColorDark),
    primaryColorLight: _gray(theme.primaryColorLight),
    scaffoldBackgroundColor: _gray(theme.scaffoldBackgroundColor),
    secondaryHeaderColor: _gray(theme.secondaryHeaderColor),
    shadowColor: Colors.transparent,
    splashColor: Colors.transparent,
    unselectedWidgetColor: _gray(theme.unselectedWidgetColor),
    splashFactory: NoSplash.splashFactory,
    applyElevationOverlayColor: false,
    iconTheme: theme.iconTheme.copyWith(
      color: _optionalGray(theme.iconTheme.color),
    ),
    primaryIconTheme: theme.primaryIconTheme.copyWith(
      color: _optionalGray(theme.primaryIconTheme.color),
    ),
    textTheme: _grayTextTheme(theme.textTheme),
    primaryTextTheme: _grayTextTheme(theme.primaryTextTheme),
    chipTheme: modern?.chipTheme(colors),
    inputDecorationTheme: modern == null
        ? null
        : theme.inputDecorationTheme.copyWith(
            fillColor: colors.surfaceContainer,
            border: appInputBorder(colors, radius: modern.controlRadius),
          ),
    listTileTheme: modern == null
        ? null
        : theme.listTileTheme.copyWith(
            titleTextStyle: _grayTextStyle(theme.listTileTheme.titleTextStyle),
            subtitleTextStyle: _grayTextStyle(
              theme.listTileTheme.subtitleTextStyle,
            ),
          ),
    cardTheme: modern == null
        ? null
        : theme.cardTheme.copyWith(color: colors.surfaceContainerLow),
    menuTheme: modern == null
        ? null
        : MenuThemeData(
            style: theme.menuTheme.style?.copyWith(
              backgroundColor: WidgetStatePropertyAll(colors.surface),
              elevation: const WidgetStatePropertyAll(0),
            ),
            submenuIcon: theme.menuTheme.submenuIcon,
          ),
    buttonTheme: theme.buttonTheme.copyWith(colorScheme: colors),
    segmentedButtonTheme: theme.segmentedButtonTheme.copyWith(
      style: (theme.segmentedButtonTheme.style ?? const ButtonStyle()).copyWith(
        animationDuration: Duration.zero,
      ),
    ),
    dialogTheme: theme.dialogTheme.copyWith(
      backgroundColor: colors.surface.withValues(alpha: 1),
      barrierColor: Colors.transparent,
      elevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      shape: dialogShape is OutlinedBorder
          ? dialogShape.copyWith(side: dialogBorder)
          : dialogShape ??
                RoundedRectangleBorder(
                  borderRadius: const BorderRadius.all(Radius.circular(28)),
                  side: dialogBorder,
                ),
    ),
    popupMenuTheme: theme.popupMenuTheme.copyWith(
      shape: modern == null
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(modern.controlRadius),
              side: dialogBorder,
            ),
      color: colors.surface.withValues(alpha: 1),
      elevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
    ),
    bottomSheetTheme: theme.bottomSheetTheme.copyWith(
      backgroundColor: colors.surface.withValues(alpha: 1),
      modalBackgroundColor: colors.surface.withValues(alpha: 1),
      modalBarrierColor: Colors.transparent,
      elevation: 0,
      modalElevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
    ),
  );
  _themes[theme] = result;
  _themes[result] = result;
  return result;
}

Color _gray(Color color) {
  final luminance = color.computeLuminance();
  final component = luminance <= 0.0031308
      ? luminance * 12.92
      : 1.055 * math.pow(luminance, 1 / 2.4) - 0.055;
  return Color.from(
    alpha: color.a,
    red: component,
    green: component,
    blue: component,
    colorSpace: color.colorSpace,
  );
}

Color? _optionalGray(Color? color) => color == null ? null : _gray(color);

TextStyle? _grayTextStyle(TextStyle? style) => style?.copyWith(
  color: _optionalGray(style.color),
  backgroundColor: _optionalGray(style.backgroundColor),
  decorationColor: _optionalGray(style.decorationColor),
);

TextTheme _grayTextTheme(TextTheme text) => text.copyWith(
  displayLarge: _grayTextStyle(text.displayLarge),
  displayMedium: _grayTextStyle(text.displayMedium),
  displaySmall: _grayTextStyle(text.displaySmall),
  headlineLarge: _grayTextStyle(text.headlineLarge),
  headlineMedium: _grayTextStyle(text.headlineMedium),
  headlineSmall: _grayTextStyle(text.headlineSmall),
  titleLarge: _grayTextStyle(text.titleLarge),
  titleMedium: _grayTextStyle(text.titleMedium),
  titleSmall: _grayTextStyle(text.titleSmall),
  bodyLarge: _grayTextStyle(text.bodyLarge),
  bodyMedium: _grayTextStyle(text.bodyMedium),
  bodySmall: _grayTextStyle(text.bodySmall),
  labelLarge: _grayTextStyle(text.labelLarge),
  labelMedium: _grayTextStyle(text.labelMedium),
  labelSmall: _grayTextStyle(text.labelSmall),
);
