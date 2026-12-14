import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/reader/system_bars.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('venera/method_channel');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final android = TargetPlatformVariant.only(TargetPlatform.android);

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('a replacement waits for the old system bars request', (
    tester,
  ) async {
    final requests = <bool>[];
    final firstRequest = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add((call.arguments as Map)['hidden'] as bool);
      if (requests.length == 1) await firstRequest.future;
      return null;
    });

    final oldReader = ReaderSystemBarsController(shouldHide: () => false);
    final newReader = ReaderSystemBarsController(shouldHide: () => true);
    final oldEnter = oldReader.attach(null);
    await tester.pump();
    expect(requests, [false]);

    final newEnter = newReader.attach(null);
    final oldExit = oldReader.dispose();
    await tester.pump();
    expect(requests, [false]);

    firstRequest.complete();
    await Future.wait([oldEnter, newEnter, oldExit]);
    expect(requests, [false, true]);
    await newReader.dispose();
    expect(requests, [false, true, false]);
  }, variant: android);

  testWidgets('returning to a reader restores its system bars preference', (
    tester,
  ) async {
    final requests = <bool>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests.add((call.arguments as Map)['hidden'] as bool);
      return null;
    });
    final first = ReaderSystemBarsController(shouldHide: () => true);
    final second = ReaderSystemBarsController(shouldHide: () => false);
    await first.attach(null);
    await second.attach(null);
    await second.dispose();
    expect(requests, [true, false, true]);
    await first.dispose();
    expect(requests, [true, false, true, false]);
  }, variant: android);

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      'uses Flutter system UI on ${platform.name} without the channel',
      (tester) async {
        final nativeRequests = <bool>[];
        final nativeMethods = <String>[];
        final flutterModes = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          nativeMethods.add(call.method);
          nativeRequests.add((call.arguments as Map)['hidden'] as bool);
          throw MissingPluginException();
        });
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
            flutterModes.add(call.arguments as String);
          }
          return null;
        });

        final controller = ReaderSystemBarsController(shouldHide: () => true);
        await controller.attach(null);
        await controller.dispose();
        expect(nativeMethods, everyElement('setReaderSystemBarsHidden'));
        expect(
          nativeRequests,
          platform == TargetPlatform.android ? [true, false] : isEmpty,
        );
        expect(flutterModes, [
          'SystemUiMode.immersive',
          'SystemUiMode.edgeToEdge',
        ]);
      },
      variant: TargetPlatformVariant.only(platform),
    );
  }

  for (final sdkInt in [28, 29]) {
    for (final exit in [false, true]) {
      testWidgets(
        'Android API $sdkInt clears Flutter immersion on ${exit ? 'exit' : 'show'}',
        (tester) async {
          final requests = <Object?>[];
          messenger.setMockMethodCallHandler(channel, (call) async {
            final hidden = (call.arguments as Map)['hidden'] as bool;
            requests.add('native $hidden');
            if (hidden) throw PlatformException(code: 'SYSTEM_BARS_ERROR');
            return null;
          });
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'SystemChrome.setEnabledSystemUIMode' ||
                call.method == 'SystemChrome.setEnabledSystemUIOverlays') {
              requests.add(call.arguments);
            }
            return null;
          });

          var hidden = true;
          final controller = ReaderSystemBarsController(
            shouldHide: () => hidden,
            readSdkInt: () async => sdkInt,
          );
          await controller.attach(null);
          expect(requests, ['native true', 'SystemUiMode.immersive']);
          if (exit) {
            await controller.dispose();
          } else {
            hidden = false;
            await controller.update();
          }
          expect(requests, [
            'native true',
            'SystemUiMode.immersive',
            'native false',
            sdkInt == 28
                ? ['SystemUiOverlay.top', 'SystemUiOverlay.bottom']
                : 'SystemUiMode.edgeToEdge',
          ]);
          if (!exit) await controller.dispose();
        },
        variant: android,
      );
    }
  }
}
