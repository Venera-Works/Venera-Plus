import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'volume_listener.dart';

/// Gives Android volume keys to the visible page, releasing them for normal
/// volume adjustment while a dialog, text field, or another page is active.
class VolumePageScope extends StatefulWidget {
  const VolumePageScope({
    super.key,
    this.enabled = true,
    this.active = true,
    required this.onPrevious,
    required this.onNext,
    required this.child,
  }) : _fallback = false,
       longPressUpBack = false;

  const VolumePageScope._fallback({
    required this.longPressUpBack,
    required this.enabled,
    required this.onPrevious,
    required this.onNext,
    required this.child,
  }) : active = true,
       _fallback = true;

  final bool enabled;
  final bool active;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final Widget child;
  final bool _fallback;
  final bool longPressUpBack;

  /// Allows widget tests to install a simulated Android platform channel.
  /// Native availability normally follows the running OS, not Theme.platform.
  @visibleForTesting
  static bool? debugPlatformSupportedOverride;

  /// Whether native volume-key navigation is available on this platform.
  static bool get platformSupported =>
      debugPlatformSupportedOverride ?? (!kIsWeb && Platform.isAndroid);

  /// Whether the broker is reconciling a native subscription.
  ///
  /// EventChannel cancellation may return a completed future from the root
  /// zone. Widget tests must let that zone run before pumping the remainder of
  /// this channel's cancellation, rather than waiting on every platform channel.
  @visibleForTesting
  static bool get debugSynchronizationPending =>
      _VolumeNavigation.instance._scheduled ||
      _VolumeNavigation.instance._syncing;

  @override
  State<VolumePageScope> createState() => _VolumePageScopeState();
}

class _VolumePageScopeState extends State<VolumePageScope> {
  final _routes = <ModalRoute<dynamic>>[];
  ValueListenable<TickerModeData>? _tickerMode;
  bool _attached = true;

  bool get current => canCapture && _routes.every((route) => route.isCurrent);

  bool get canCapture =>
      mounted &&
      _attached &&
      widget.active &&
      (_tickerMode?.value.enabled ?? false) &&
      _routes.every((route) => route.isActive);

  @override
  void initState() {
    super.initState();
    _VolumeNavigation.instance.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateTickerMode();
    _routes.clear();
    final ownRoute = ModalRoute.of(context);
    if (ownRoute != null) _routes.add(ownRoute);
    // A root dialog can cover a page inside the main nested Navigator without
    // changing that page's own route. Include the enclosing route of each
    // ancestor Navigator as well.
    context.visitAncestorElements((element) {
      if (element.widget is Navigator) {
        final parentRoute = ModalRoute.of(element);
        if (parentRoute != null && !_routes.contains(parentRoute)) {
          _routes.add(parentRoute);
        }
      }
      return true;
    });
    _VolumeNavigation.instance.refresh();
  }

  @override
  void didUpdateWidget(VolumePageScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    _VolumeNavigation.instance.refresh();
  }

  @override
  void activate() {
    super.activate();
    _attached = true;
    _updateTickerMode();
    _VolumeNavigation.instance.refresh();
  }

  @override
  void deactivate() {
    _attached = false;
    _VolumeNavigation.instance.refresh();
    super.deactivate();
  }

  @override
  void dispose() {
    _tickerMode?.removeListener(_VolumeNavigation.instance.refresh);
    _VolumeNavigation.instance.remove(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;

  void _updateTickerMode() {
    final notifier = TickerMode.getValuesNotifier(context);
    if (identical(notifier, _tickerMode)) return;
    _tickerMode?.removeListener(_VolumeNavigation.instance.refresh);
    _tickerMode = notifier;
    notifier.addListener(_VolumeNavigation.instance.refresh);
  }
}

/// Optional scrolling for the current route, including dialogs. A reader's
/// own volume-key setting takes precedence over this fallback.
class VolumeKeyScrollScope extends StatelessWidget {
  const VolumeKeyScrollScope({
    super.key,
    required this.enabled,
    this.longPressUpBack = false,
    required this.child,
  });

  final bool enabled;
  final bool longPressUpBack;
  final Widget child;

  @override
  Widget build(BuildContext context) => VolumePageScope._fallback(
    enabled: enabled,
    longPressUpBack: longPressUpBack,
    onPrevious: () => _scroll(context, false),
    onNext: () => _scroll(context, true),
    child: child,
  );

  void _scroll(BuildContext context, bool forward) {
    // Search the root overlay so dialogs win over the reader underneath.
    final root =
        Navigator.maybeOf(context, rootNavigator: true)?.context ?? context;
    final screen = Offset.zero & MediaQuery.sizeOf(context);
    ScrollableState? target;
    var largestArea = 0.0;

    void visit(Element element) {
      final widget = element.widget;
      if ((widget is Offstage && widget.offstage) ||
          (widget is TickerMode && !widget.enabled) ||
          (widget is IgnorePointer && widget.ignoring) ||
          (widget is AbsorbPointer && widget.absorbing) ||
          (widget is VolumePageScope && !widget._fallback)) {
        return;
      }
      if (element is StatefulElement && element.state is ScrollableState) {
        final scrollable = element.state as ScrollableState;
        final position = scrollable.position;
        if (axisDirectionToAxis(position.axisDirection) == Axis.vertical &&
            position.hasViewportDimension &&
            position.hasContentDimensions &&
            position.viewportDimension > 0 &&
            position.maxScrollExtent > position.minScrollExtent &&
            _isCurrentRoute(element)) {
          final box = element.findRenderObject();
          if (box is RenderBox && box.attached && box.hasSize) {
            final bounds = (box.localToGlobal(Offset.zero) & box.size)
                .intersect(screen);
            final area = bounds.width * bounds.height;
            if (!bounds.isEmpty && area >= largestArea) {
              largestArea = area;
              target = scrollable;
            }
          }
        }
      }
      element.visitChildElements(visit);
    }

    root.visitChildElements(visit);
    final position = target?.position;
    if (position == null) return;
    final direction = position.axisDirection == AxisDirection.up ? -1 : 1;
    // pointerScroll also coordinates NestedScrollView's header and inner list,
    // and clamps instantly at either edge without a scroll animation.
    position.pointerScroll(
      position.viewportDimension * 0.9 * (forward ? direction : -direction),
    );
  }

  bool _isCurrentRoute(BuildContext context) {
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    var current = true;
    context.visitAncestorElements((element) {
      if (element.widget is Navigator &&
          ModalRoute.of(element)?.isCurrent == false) {
        current = false;
        return false;
      }
      return true;
    });
    return current;
  }
}

/// Install once on each Navigator that can cover a volume-controlled page.
class VolumeNavigationObserver extends NavigatorObserver {
  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _VolumeNavigation.instance.routeChanged();
    // Navigator updates its Overlay/TickerMode after announcing the new top
    // route. Re-evaluate after that frame as well, including dialog dismissal.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _VolumeNavigation.instance.refresh();
    });
  }
}

class _VolumeNavigation with WidgetsBindingObserver {
  static final instance = _VolumeNavigation();

  final _scopes = <_VolumePageScopeState>[];
  VolumeListener? _listener;
  bool _syncing = false;
  bool _scheduled = false;
  bool _backInProgress = false;
  bool _cancelHeldKey = false;

  void routeChanged() {
    // A press started on the old route must not dismiss the new one.
    // Cancelling the subscription also cancels Android's pending timer.
    if (_listener?.longPressUpBack == true) _cancelHeldKey = true;
    refresh();
  }

  AppLifecycleState? _lifecycle;

  bool get _supported => VolumePageScope.platformSupported;

  bool get _foreground =>
      _supported &&
      (_lifecycle == null || _lifecycle == AppLifecycleState.resumed);

  bool get _editing {
    final context = FocusManager.instance.primaryFocus?.context;
    return context != null &&
        context.mounted &&
        (context.widget is EditableText ||
            context.findAncestorWidgetOfExactType<EditableText>() != null);
  }

  _VolumePageScopeState? get _pager {
    if (!_foreground || _editing) return null;
    for (final scope in _scopes.reversed) {
      if (!scope.widget._fallback && scope.current) return scope;
    }
    return null;
  }

  _VolumePageScopeState? get _owner {
    final pager = _pager;
    return pager?.widget.enabled == true ? pager : null;
  }

  _VolumePageScopeState? get _capture {
    if (!_foreground || _editing || _pager?.widget.enabled == false) {
      return null;
    }
    for (final scope in _scopes.reversed) {
      if (scope.widget._fallback && scope.widget.enabled && scope.canCapture) {
        return scope;
      }
    }
    return null;
  }

  void _dispatch(bool forward) {
    if (_cancelHeldKey) return;
    final target = _owner ?? _capture;
    if (forward) {
      target?.widget.onNext();
    } else {
      target?.widget.onPrevious();
    }
  }

  Future<void> _back() async {
    if (_cancelHeldKey) return;
    final capture = _capture;
    if (capture == null || !capture.widget.longPressUpBack || _backInProgress) {
      return;
    }
    var navigator = Navigator.maybeOf(capture.context, rootNavigator: true);
    if (navigator == null) {
      // The app-level policy is above its Navigator. A comic policy is below
      // it; both must address the root so a modal wins over a nested page.
      void visit(Element element) {
        if (navigator != null) return;
        if (element is StatefulElement && element.state is NavigatorState) {
          navigator = element.state as NavigatorState;
        } else {
          element.visitChildElements(visit);
        }
      }

      capture.context.visitChildElements(visit);
    }
    if (navigator == null) return;
    _backInProgress = true;
    try {
      // Honor PopScope, including the app shell's nested navigator forwarding.
      // An unhandled root Back is consumed instead of exiting the application.
      await navigator!.maybePop();
    } finally {
      _backInProgress = false;
    }
  }

  void add(_VolumePageScopeState scope) {
    if (_scopes.isEmpty) {
      _lifecycle = WidgetsBinding.instance.lifecycleState;
      WidgetsBinding.instance.addObserver(this);
      FocusManager.instance.addListener(refresh);
    }
    _scopes.add(scope);
    refresh();
  }

  void remove(_VolumePageScopeState scope) {
    _scopes.remove(scope);
    if (_scopes.isEmpty) {
      WidgetsBinding.instance.removeObserver(this);
      FocusManager.instance.removeListener(refresh);
    }
    refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    refresh();
  }

  void refresh() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      unawaited(_syncListener());
    });
  }

  // Serialize cancel/relisten: cancelling an old EventChannel subscription
  // after opening its replacement would otherwise cancel the new native sink.
  Future<void> _syncListener() async {
    if (_syncing) return;
    _syncing = true;
    try {
      while (true) {
        final needed = _owner != null || _capture != null;
        final longPressUpBack = _capture?.widget.longPressUpBack == true;
        if (_listener != null &&
            (_cancelHeldKey ||
                !needed ||
                _listener!.longPressUpBack != longPressUpBack)) {
          _cancelHeldKey = false;
          final previous = _listener;
          _listener = null;
          await previous?.cancel();
          continue;
        }
        if (needed && _listener == null) {
          _listener = VolumeListener(
            onUp: () => _dispatch(false),
            onDown: () => _dispatch(true),
            onBack: () => unawaited(_back()),
            longPressUpBack: longPressUpBack,
          )..listen();
        }
        return;
      }
    } finally {
      _syncing = false;
    }
  }
}
