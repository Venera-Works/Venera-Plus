import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/eink_theme.dart';

bool _isNeutral(Color color) =>
    (color.r - color.g).abs() < 0.01 && (color.g - color.b).abs() < 0.01;

void main() {
  test('e-ink palettes are neutral in light and dark themes', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final original = ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.deepPurple,
          brightness: brightness,
        ),
      );
      final grayscale = eInkTheme(original);

      expect(grayscale.brightness, brightness);
      expect(
        grayscale.segmentedButtonTheme.style?.animationDuration,
        Duration.zero,
      );
      expect(_isNeutral(original.colorScheme.primary), isFalse);
      for (final pair in <(Color, Color)>[
        (original.colorScheme.primary, grayscale.colorScheme.primary),
        (original.colorScheme.secondary, grayscale.colorScheme.secondary),
        (original.colorScheme.tertiary, grayscale.colorScheme.tertiary),
        (original.colorScheme.error, grayscale.colorScheme.error),
        (original.colorScheme.surface, grayscale.colorScheme.surface),
        (
          original.colorScheme.surfaceContainerHighest,
          grayscale.colorScheme.surfaceContainerHighest,
        ),
        (original.colorScheme.outline, grayscale.colorScheme.outline),
        (
          original.colorScheme.inversePrimary,
          grayscale.colorScheme.inversePrimary,
        ),
      ]) {
        expect(_isNeutral(pair.$2), isTrue);
        expect(
          pair.$2.computeLuminance(),
          closeTo(pair.$1.computeLuminance(), 0.01),
        );
      }
    }
  });

  testWidgets('global E-Ink setting toggles grayscale and restores the seed', (
    tester,
  ) async {
    final previousSettings =
        jsonDecode(jsonEncode(appdata.toJson()['settings']))
            as Map<String, dynamic>;
    addTearDown(() => appdata.settings.replaceAll(previousSettings));
    appdata.settings['deviceId'] = '';
    appdata.settings['deviceSpecificSettings'] = <String, dynamic>{};
    appdata.settings['eInkRefreshEnabled'] = false;

    const probeKey = ValueKey('theme-probe');
    final originalTheme = ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepOrange),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: originalTheme,
        builder: (context, child) => AnimationPolicy(
          listenable: appdata.settings,
          animationsDisabled: () =>
              appdata.settings.getDeviceReaderSetting('eInkRefreshEnabled') ==
              true,
          child: child!,
        ),
        home: const Scaffold(body: SizedBox(key: probeKey)),
      ),
    );

    Color currentPrimary() =>
        Theme.of(tester.element(find.byKey(probeKey))).colorScheme.primary;

    expect(currentPrimary(), originalTheme.colorScheme.primary);
    expect(
      AnimationPolicy.disabledOf(tester.element(find.byKey(probeKey))),
      isFalse,
    );

    appdata.settings['eInkRefreshEnabled'] = true;
    await tester.pump();
    expect(_isNeutral(currentPrimary()), isTrue);
    expect(
      AnimationPolicy.disabledOf(tester.element(find.byKey(probeKey))),
      isTrue,
    );

    appdata.settings['eInkRefreshEnabled'] = false;
    await tester.pump();
    expect(currentPrimary(), originalTheme.colorScheme.primary);
    expect(
      AnimationPolicy.disabledOf(tester.element(find.byKey(probeKey))),
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });
}
