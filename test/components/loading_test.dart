import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/foundation/res.dart';

void main() {
  testWidgets('default policy retries a failed result three times', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: _LoadingPage(
          loadData: () async {
            calls++;
            return const Res.error('failed');
          },
          onDataLoaded: () async {},
        ),
      ),
    );
    expect(calls, 1);
    for (var i = 1; i <= 3; i++) {
      await tester.pump(const Duration(milliseconds: 200));
      expect(calls, i + 1);
    }
    await tester.pump();
    expect(find.byType(NetworkError), findsOneWidget);
  });

  for (final postLoad in [false, true]) {
    testWidgets('加载异常显示可重试错误（onDataLoaded=$postLoad）', (tester) async {
      var attempt = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: _LoadingPage(
            loadData: () async {
              attempt++;
              if (attempt == 1 && !postLoad) throw StateError('load failed');
              return const Res('ready');
            },
            onDataLoaded: () async {
              if (attempt == 1 && postLoad) throw StateError('callback failed');
            },
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(NetworkError), findsOneWidget);
      expect(
        find.textContaining(postLoad ? 'callback failed' : 'load failed'),
        findsOneWidget,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(find.text('ready'), findsOneWidget);
      expect(attempt, 2);
    });
  }

  testWidgets('入场转场窗口内加载完成后快速返回不触发正文构建或销毁后 setState', (tester) async {
    final result = Completer<Res<String>>();
    final navigator = GlobalKey<NavigatorState>();
    var buildContentCalls = 0;
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(
      navigator.currentState!.push<void>(
        PageRouteBuilder(
          pageBuilder: (_, _, _) => _LoadingPage(
            loadData: () => result.future,
            onDataLoaded: () async {},
            onBuildContent: () => buildContentCalls++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    result.complete(const Res('ready'));
    await tester.pump();
    final state = tester.state<_LoadingPageState>(find.byType(_LoadingPage));
    expect(state.data, 'ready');
    expect(state.isLoading, isTrue);
    expect(buildContentCalls, 0);
    expect(find.text('ready'), findsNothing);

    navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(_LoadingPage), findsNothing);
    expect(buildContentCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('页面快速返回后异步抛错不更新已销毁 State', (tester) async {
    final result = Completer<Res<String>>();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(
      navigator.currentState!.push<void>(
        PageRouteBuilder(
          pageBuilder: (_, _, _) => _LoadingPage(
            loadData: () => result.future,
            onDataLoaded: () async {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    navigator.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    result.completeError(StateError('late load error'));
    await tester.pump();
    expect(find.byType(_LoadingPage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('入场转场窗口内加载完成后触发 retry 清理旧监听，等待新一轮完成才展示正文', (tester) async {
    final first = Completer<Res<String>>();
    final second = Completer<Res<String>>();
    final navigator = GlobalKey<NavigatorState>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(
      navigator.currentState!.push<void>(
        PageRouteBuilder(
          pageBuilder: (_, _, _) => _LoadingPage(
            loadData: () => calls++ == 0 ? first.future : second.future,
            onDataLoaded: () async {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    first.complete(const Res('first'));
    await tester.pump();
    final state = tester.state<_LoadingPageState>(find.byType(_LoadingPage));
    expect(state.data, 'first');
    expect(state.isLoading, isTrue);
    expect(find.text('first'), findsNothing);

    state.retry();
    await tester.pump();
    expect(calls, 2);

    // 跑完剩余的 300ms 入场转场，旧转场监听不得提前结束 loading 或展示旧数据。
    await tester.pump(const Duration(milliseconds: 350));
    expect(state.isLoading, isTrue);
    expect(find.text('first'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    second.complete(const Res('second'));
    await tester.pump();
    expect(state.isLoading, isFalse);
    expect(find.text('second'), findsOneWidget);
    expect(find.text('first'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('预测性返回手势中数据先就绪再触及 dismissed 后取消回弹时正常展示正文', (tester) async {
    final result = Completer<Res<String>>();
    final navigator = GlobalKey<NavigatorState>();
    final route = _PredictiveBackTestRoute(
      pageBuilder: (_, _, _) => _LoadingPage(
        loadData: () => result.future,
        onDataLoaded: () async {},
      ),
    );
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(navigator.currentState!.push<void>(route));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.completed);

    route.handleStartBackGesture(progress: 1.0);
    route.startReversing();
    await tester.pump(const Duration(milliseconds: 50));
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.reverse);

    result.complete(const Res('ready'));
    await tester.pump();
    final state = tester.state<_LoadingPageState>(find.byType(_LoadingPage));
    expect(state.isLoading, isTrue);
    expect(find.text('ready'), findsNothing);

    route.handleUpdateBackGestureProgress(progress: 0.0);
    await tester.pump();
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.dismissed);
    expect(state.isLoading, isTrue);

    route.handleCancelBackGesture();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.completed);
    expect(state.isLoading, isFalse);
    expect(find.text('ready'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('预测性返回手势触及 dismissed 后数据就绪再取消回弹时正常展示正文', (tester) async {
    final result = Completer<Res<String>>();
    final navigator = GlobalKey<NavigatorState>();
    final route = PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => _LoadingPage(
        loadData: () => result.future,
        onDataLoaded: () async {},
      ),
    );
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const SizedBox()),
    );
    unawaited(navigator.currentState!.push<void>(route));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.completed);

    route.handleStartBackGesture(progress: 1.0);
    route.handleUpdateBackGestureProgress(progress: 0.0);
    await tester.pump();
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.dismissed);

    result.complete(const Res('ready'));
    await tester.pump();
    final state = tester.state<_LoadingPageState>(find.byType(_LoadingPage));
    expect(state.isLoading, isTrue);
    expect(find.text('ready'), findsNothing);

    route.handleCancelBackGesture();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(route.isActive, isTrue);
    expect(route.animation!.status, AnimationStatus.completed);
    expect(state.isLoading, isFalse);
    expect(find.text('ready'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final oldSucceeds in [false, true]) {
    testWidgets('重试之后忽略上一轮迟到的结果（success=$oldSucceeds）', (tester) async {
      final old = Completer<Res<String>>();
      var calls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: _LoadingPage(
            loadData: () =>
                calls++ == 0 ? old.future : Future.value(const Res('new')),
            onDataLoaded: () async {},
          ),
        ),
      );
      final state = tester.state<_LoadingPageState>(find.byType(_LoadingPage));
      state.retry();
      await tester.pump();
      expect(find.text('new'), findsOneWidget);
      if (oldSucceeds) {
        old.complete(const Res('old'));
      } else {
        old.completeError(StateError('late error'));
      }
      await tester.pump();
      expect(find.text('new'), findsOneWidget);
      expect(find.byType(NetworkError), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final retry in [false, true]) {
    testWidgets(
      'loading ignores post-load completion after disposal (retry=$retry)',
      (tester) async {
        final dataLoaded = Completer<void>();
        var waitForDataLoaded = !retry;
        var onDataLoadedCalls = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: _LoadingPage(
              loadData: () async => const Res('ready'),
              onDataLoaded: () async {
                onDataLoadedCalls++;
                if (waitForDataLoaded) await dataLoaded.future;
              },
            ),
          ),
        );
        await tester.pump();
        if (retry) {
          expect(find.text('ready'), findsOneWidget);
          waitForDataLoaded = true;
          await tester.tap(find.text('Retry'));
          await tester.pump();
        }
        expect(onDataLoadedCalls, retry ? 2 : 1);

        await tester.pumpWidget(const SizedBox.shrink());
        dataLoaded.complete();
        await tester.pump();

        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final success in [false, true]) {
    testWidgets('retry ignores a result after disposal (success=$success)', (
      tester,
    ) async {
      final result = Completer<Res<String>>();
      var loadCalls = 0;
      var onDataLoadedCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: _LoadingPage(
            loadData: () {
              loadCalls++;
              return loadCalls == 1
                  ? Future.value(const Res('ready'))
                  : result.future;
            },
            onDataLoaded: () async => onDataLoadedCalls++,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Retry'));
      await tester.pump();
      expect(loadCalls, 2);

      await tester.pumpWidget(const SizedBox.shrink());
      result.complete(success ? const Res('done') : const Res.error('failed'));
      await tester.pump();

      expect(onDataLoadedCalls, 1);
      expect(loadCalls, 2);
      expect(tester.takeException(), isNull);
    });
  }
}

class _LoadingPage extends StatefulWidget {
  const _LoadingPage({
    required this.loadData,
    required this.onDataLoaded,
    this.onBuildContent,
  });

  final Future<Res<String>> Function() loadData;
  final Future<void> Function() onDataLoaded;
  final VoidCallback? onBuildContent;

  @override
  State<_LoadingPage> createState() => _LoadingPageState();
}

class _LoadingPageState extends LoadingState<_LoadingPage, String> {
  @override
  Future<Res<String>> loadData() => widget.loadData();

  @override
  Future<void> onDataLoaded() => widget.onDataLoaded();

  @override
  Widget buildContent(BuildContext context, String data) {
    widget.onBuildContent?.call();
    return Column(
      children: [
        Text(data),
        TextButton(onPressed: retry, child: const Text('Retry')),
      ],
    );
  }
}

class _PredictiveBackTestRoute extends PageRouteBuilder<void> {
  _PredictiveBackTestRoute({required super.pageBuilder});

  void startReversing() {
    unawaited(
      controller!.animateBack(0.5, duration: const Duration(milliseconds: 100)),
    );
  }
}
