import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
// screen_retriever 由 window_manager 引入并锁定在 pubspec.lock 中。
// ignore: depend_on_referenced_packages
import 'package:screen_retriever/screen_retriever.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/app_exit.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:window_manager/window_manager.dart';

const _kTitleBarHeight = 36.0;

class WindowFrameController extends InheritedWidget {
  /// Whether the window frame is hidden.
  final bool isWindowFrameHidden;
  final bool sidebarCollapsed;
  final VoidCallback? toggleSidebar;

  /// Sets the visibility of the window frame.
  final void Function(bool) setWindowFrame;

  /// Adds a listener that will be called when close button is clicked.
  /// The listener should return `true` to allow the window to be closed.
  final void Function(WindowCloseListener listener, {bool runFirst})
  addCloseListener;

  /// Removes a close listener.
  final void Function(WindowCloseListener listener) removeCloseListener;

  const WindowFrameController._create({
    required this.isWindowFrameHidden,
    required this.sidebarCollapsed,
    required this.toggleSidebar,
    required this.setWindowFrame,
    required this.addCloseListener,
    required this.removeCloseListener,
    required super.child,
  });

  @override
  bool updateShouldNotify(WindowFrameController oldWidget) =>
      oldWidget.isWindowFrameHidden != isWindowFrameHidden ||
      oldWidget.sidebarCollapsed != sidebarCollapsed ||
      oldWidget.toggleSidebar != toggleSidebar;
}

class WindowFrame extends StatefulWidget {
  const WindowFrame(this.child, {this.debugAction, super.key});

  final Widget child;

  final VoidCallback? debugAction;

  @override
  State<WindowFrame> createState() => _WindowFrameState();

  static WindowFrameController of(BuildContext context) {
    return maybeOf(context)!;
  }

  static WindowFrameController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WindowFrameController>();
}

typedef WindowCloseListener = bool Function();

class _WindowFrameState extends State<WindowFrame> with WindowListener {
  bool isWindowFrameHidden = false;
  bool _sidebarCollapsed = false;
  bool useDarkTheme = false;
  var closeListeners = <WindowCloseListener>[];

  @override
  void initState() {
    super.initState();
    if (App.isDesktop) windowManager.addListener(this);
  }

  @override
  void dispose() {
    if (App.isDesktop) windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowEnterFullScreen() => setWindowFrame(false);

  @override
  void onWindowLeaveFullScreen() => setWindowFrame(true);

  /// Sets the visibility of the window frame.
  void setWindowFrame(bool show) {
    if (isWindowFrameHidden == !show) return;
    setState(() {
      isWindowFrameHidden = !show;
    });
  }

  void _toggleSidebar() =>
      setState(() => _sidebarCollapsed = !_sidebarCollapsed);

  /// Adds a listener that will be called when close button is clicked.
  /// The listener should return `true` to allow the window to be closed.
  void addCloseListener(WindowCloseListener listener, {bool runFirst = false}) {
    if (runFirst) {
      closeListeners.insert(0, listener);
    } else {
      closeListeners.add(listener);
    }
  }

  /// Removes a close listener.
  void removeCloseListener(WindowCloseListener listener) {
    closeListeners.remove(listener);
  }

  Future<void> _onClose() async {
    for (final listener in closeListeners.toList()) {
      if (!listener()) return;
    }
    try {
      await exitApp();
    } catch (error, stackTrace) {
      Log.error(
        'Window close',
        'Failed to save reading data before exit: $error',
        stackTrace,
      );
      showToast(context: App.rootContext, message: 'Saved Failed'.tl);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (App.isMobile) return widget.child;

    final modern = context.modernTheme != null;
    final canToggle = modern && context.width > changePoint2;
    final media = MediaQuery.of(context);
    Widget body = Stack(
      children: [
        Positioned.fill(
          // 现代标题栏不透明，图片画布和手势必须使用栏下的实际区域。
          // 经典标题栏仍覆盖在内容上方，由页面按顶部安全边距避让。
          top: modern && !isWindowFrameHidden ? _kTitleBarHeight : 0,
          child: LayoutBuilder(
            builder: (context, constraints) => MediaQuery(
              data: media.copyWith(
                size: modern ? constraints.biggest : null,
                padding: !modern && !isWindowFrameHidden
                    ? const EdgeInsets.only(top: _kTitleBarHeight)
                    : null,
              ),
              child: widget.child,
            ),
          ),
        ),
        if (!isWindowFrameHidden)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Material(
              key: const Key('window-title-bar'),
              color: modern
                  ? context.colorScheme.surfaceContainerLow
                  : Colors.transparent,
              child: Theme(
                data: Theme.of(
                  context,
                ).copyWith(brightness: useDarkTheme ? Brightness.dark : null),
                child: Builder(
                  builder: (context) {
                    return SizedBox(
                      height: _kTitleBarHeight,
                      child: Row(
                        children: [
                          if (App.isMacOS)
                            const DragToMoveArea(
                              child: SizedBox(
                                height: double.infinity,
                                width: 16,
                              ),
                            ).paddingRight(52)
                          else
                            const SizedBox(width: 12),
                          Expanded(
                            child: _WindowBrand(
                              showTitle: modern
                                  ? canToggle && !_sidebarCollapsed
                                  : context.width >= changePoint2,
                              dark:
                                  useDarkTheme ||
                                  context.brightness == Brightness.dark,
                            ),
                          ),
                          if (kDebugMode && widget.debugAction != null)
                            TextButton(
                              onPressed: widget.debugAction,
                              child: Text('Debug'),
                            ),
                          if (!App.isMacOS) _WindowButtons(onClose: _onClose),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
      ],
    );

    if (App.isLinux) {
      body = VirtualWindowFrame(child: body);
    }

    return WindowFrameController._create(
      isWindowFrameHidden: isWindowFrameHidden,
      sidebarCollapsed: canToggle && _sidebarCollapsed,
      toggleSidebar: canToggle ? _toggleSidebar : null,
      setWindowFrame: setWindowFrame,
      addCloseListener: addCloseListener,
      removeCloseListener: removeCloseListener,
      child: body,
    );
  }
}

class _WindowBrand extends StatelessWidget {
  const _WindowBrand({required this.showTitle, required this.dark});

  final bool showTitle;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    final title = Text(
      'VeneraPlus',
      style: TextStyle(
        fontSize: 13,
        color: modern != null
            ? context.colorScheme.onSurface
            : dark
            ? Colors.white
            : Colors.black,
        fontWeight: modern == null ? null : FontWeight.w600,
      ),
      overflow: TextOverflow.ellipsis,
      maxLines: 1,
    );
    final logo = Image.asset(
      'assets/app_icon.png',
      width: 24,
      height: 24,
      filterQuality: FilterQuality.medium,
    );

    final frame = WindowFrame.of(context);
    // 图标独享点击手势，标题和空白区域保留拖动、双击最大化。
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (frame.toggleSidebar != null) ...[
          const SizedBox(width: 6),
          SizedBox(
            width: _kTitleBarHeight,
            // 系统标题栏在导航器的 Overlay 外，悬停或键盘聚焦时直接显示操作图标。
            child: Semantics(
              label:
                  (frame.sidebarCollapsed
                          ? 'Expand sidebar'
                          : 'Collapse sidebar')
                      .tl,
              child: IconButton(
                key: const Key('window-sidebar-toggle'),
                onPressed: frame.toggleSidebar,
                padding: const EdgeInsets.all(6),
                style: ButtonStyle(
                  foregroundBuilder: (_, states, child) =>
                      states.contains(WidgetState.hovered) ||
                          states.contains(WidgetState.focused)
                      ? Icon(
                          frame.sidebarCollapsed ? Icons.menu : Icons.menu_open,
                        )
                      : child!,
                ),
                icon: logo,
              ),
            ),
          ),
        ],
        Expanded(
          child: DragToMoveArea(
            child: Row(
              children: [
                if (frame.toggleSidebar == null) ...[
                  const SizedBox(width: 12),
                  Semantics(label: 'VeneraPlus', child: logo),
                  const SizedBox(width: 8),
                ] else
                  const SizedBox(width: 2),
                if (showTitle) Flexible(child: title),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _WindowButtons extends StatefulWidget {
  const _WindowButtons({required this.onClose});

  final void Function() onClose;

  @override
  State<_WindowButtons> createState() => _WindowButtonsState();
}

class _WindowButtonsState extends State<_WindowButtons> with WindowListener {
  bool isMaximized = false;

  @override
  void initState() {
    windowManager.addListener(this);
    windowManager.isMaximized().then((value) {
      if (mounted && value) {
        setState(() {
          isMaximized = true;
        });
      }
    });
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() {
    setState(() {
      isMaximized = true;
    });
    super.onWindowMaximize();
  }

  @override
  void onWindowUnmaximize() {
    setState(() {
      isMaximized = false;
    });
    super.onWindowUnmaximize();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final modern = context.modernTheme;
    final colors = context.colorScheme;
    final color = dark ? Colors.white : Colors.black;
    final hoverColor = modern != null
        ? colors.surfaceContainerHigh
        : dark
        ? Colors.white30
        : Colors.black12;

    return SizedBox(
      width: 138,
      height: _kTitleBarHeight,
      child: Row(
        children: [
          WindowButton(
            icon: modern == null
                ? MinimizeIcon(color: color)
                : Icon(Icons.remove_rounded, size: 18, color: colors.onSurface),
            hoverColor: hoverColor,
            onPressed: () async {
              bool isMinimized = await windowManager.isMinimized();
              if (isMinimized) {
                windowManager.restore();
              } else {
                windowManager.minimize();
              }
            },
          ),
          if (isMaximized)
            WindowButton(
              icon: modern == null
                  ? RestoreIcon(color: color)
                  : Icon(
                      Icons.filter_none_rounded,
                      size: 14,
                      color: colors.onSurface,
                    ),
              hoverColor: hoverColor,
              onPressed: () {
                windowManager.unmaximize();
              },
            )
          else
            WindowButton(
              icon: modern == null
                  ? MaximizeIcon(color: color)
                  : Icon(
                      Icons.crop_square_rounded,
                      size: 17,
                      color: colors.onSurface,
                    ),
              hoverColor: hoverColor,
              onPressed: () {
                windowManager.maximize();
              },
            ),
          WindowButton(
            icon: modern == null
                ? CloseIcon(color: color)
                : Icon(Icons.close_rounded, size: 18, color: colors.onSurface),
            hoverIcon: modern == null
                ? CloseIcon(color: !dark ? Colors.white : Colors.black)
                : Icon(Icons.close_rounded, size: 18, color: colors.onError),
            hoverColor: modern == null ? Colors.red : colors.error,
            onPressed: widget.onClose,
          ),
        ],
      ),
    );
  }
}

class WindowButton extends StatefulWidget {
  const WindowButton({
    required this.icon,
    required this.onPressed,
    required this.hoverColor,
    this.hoverIcon,
    super.key,
  });

  final Widget icon;

  final void Function() onPressed;

  final Color hoverColor;

  final Widget? hoverIcon;

  @override
  State<WindowButton> createState() => _WindowButtonState();
}

class _WindowButtonState extends State<WindowButton> {
  bool isHovering = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (event) => setState(() {
        isHovering = true;
      }),
      onExit: (event) => setState(() {
        isHovering = false;
      }),
      child: GestureDetector(
        onTap: widget.onPressed,
        child: Container(
          width: 46,
          height: double.infinity,
          decoration: BoxDecoration(
            color: isHovering ? widget.hoverColor : null,
          ),
          child: isHovering ? widget.hoverIcon ?? widget.icon : widget.icon,
        ),
      ),
    );
  }
}

/// Close
class CloseIcon extends StatelessWidget {
  final Color color;

  const CloseIcon({super.key, required this.color});

  @override
  Widget build(BuildContext context) => _AlignedPaint(_ClosePainter(color));
}

class _ClosePainter extends _IconPainter {
  _ClosePainter(super.color);

  @override
  void paint(Canvas canvas, Size size) {
    Paint p = getPaint(color, true);
    canvas.drawLine(const Offset(0, 0), Offset(size.width, size.height), p);
    canvas.drawLine(Offset(0, size.height), Offset(size.width, 0), p);
  }
}

/// Maximize
class MaximizeIcon extends StatelessWidget {
  final Color color;

  const MaximizeIcon({super.key, required this.color});

  @override
  Widget build(BuildContext context) => _AlignedPaint(_MaximizePainter(color));
}

class _MaximizePainter extends _IconPainter {
  _MaximizePainter(super.color);

  @override
  void paint(Canvas canvas, Size size) {
    Paint p = getPaint(color);
    canvas.drawRect(Rect.fromLTRB(0, 0, size.width - 1, size.height - 1), p);
  }
}

/// Restore
class RestoreIcon extends StatelessWidget {
  final Color color;

  const RestoreIcon({super.key, required this.color});

  @override
  Widget build(BuildContext context) => _AlignedPaint(_RestorePainter(color));
}

class _RestorePainter extends _IconPainter {
  _RestorePainter(super.color);

  @override
  void paint(Canvas canvas, Size size) {
    Paint p = getPaint(color);
    canvas.drawRect(Rect.fromLTRB(0, 2, size.width - 2, size.height), p);
    canvas.drawLine(const Offset(2, 2), const Offset(2, 0), p);
    canvas.drawLine(const Offset(2, 0), Offset(size.width, 0), p);
    canvas.drawLine(
      Offset(size.width, 0),
      Offset(size.width, size.height - 2),
      p,
    );
    canvas.drawLine(
      Offset(size.width, size.height - 2),
      Offset(size.width - 2, size.height - 2),
      p,
    );
  }
}

/// Minimize
class MinimizeIcon extends StatelessWidget {
  final Color color;

  const MinimizeIcon({super.key, required this.color});

  @override
  Widget build(BuildContext context) => _AlignedPaint(_MinimizePainter(color));
}

class _MinimizePainter extends _IconPainter {
  _MinimizePainter(super.color);

  @override
  void paint(Canvas canvas, Size size) {
    Paint p = getPaint(color);
    canvas.drawLine(
      Offset(0, size.height / 2),
      Offset(size.width, size.height / 2),
      p,
    );
  }
}

/// Helpers
abstract class _IconPainter extends CustomPainter {
  _IconPainter(this.color);

  final Color color;

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _AlignedPaint extends StatelessWidget {
  const _AlignedPaint(this.painter);

  final CustomPainter painter;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.center,
      child: CustomPaint(size: const Size(10, 10), painter: painter),
    );
  }
}

Paint getPaint(Color color, [bool isAntiAlias = false]) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..isAntiAlias = isAntiAlias
  ..strokeWidth = 1;

class WindowPlacement {
  final Rect rect;

  final bool isMaximized;

  final double? _devicePixelRatio;

  const WindowPlacement(this.rect, this.isMaximized, [this._devicePixelRatio]);

  Future<void> applyToWindow() async {
    final displays = await _getDisplays();
    final currentRatio = _windowPixelRatio;
    final savedRatio = _devicePixelRatio ?? currentRatio;
    if (_isVisible(rect, _workAreas(displays, savedRatio))) {
      final scale = savedRatio / currentRatio;
      await windowManager.setBounds(
        (rect.topLeft * scale) & (rect.size * scale),
      );
    } else {
      final areas = _workAreas(displays, currentRatio);
      final origin = areas.isEmpty
          ? Offset.zero
          : areas
                .firstWhere(
                  (area) => area.overlaps(defaultPlacement.rect),
                  orElse: () => areas.first,
                )
                .topLeft;
      await windowManager.setBounds(defaultPlacement.rect.shift(origin));
    }

    if (isMaximized) {
      await windowManager.maximize();
    }
  }

  Future<void> writeToFile() async {
    var file = File("${App.dataPath}/window_placement");
    await file.writeAsString(
      jsonEncode({
        'width': rect.width,
        'height': rect.height,
        'x': rect.topLeft.dx,
        'y': rect.topLeft.dy,
        'isMaximized': isMaximized,
        if (_devicePixelRatio != null) 'devicePixelRatio': _devicePixelRatio,
      }),
    );
  }

  static Future<WindowPlacement> loadFromFile() async {
    try {
      var file = File("${App.dataPath}/window_placement");
      if (!file.existsSync()) {
        return defaultPlacement;
      }
      final json = jsonDecode(await file.readAsString());
      final rect = Rect.fromLTWH(
        (json['x'] as num).toDouble(),
        (json['y'] as num).toDouble(),
        (json['width'] as num).toDouble(),
        (json['height'] as num).toDouble(),
      );
      final ratio = (json['devicePixelRatio'] as num?)?.toDouble();
      return WindowPlacement(
        rect,
        json['isMaximized'],
        ratio != null && ratio.isFinite && ratio > 0 ? ratio : null,
      );
    } catch (e) {
      return defaultPlacement;
    }
  }

  static const defaultPlacement = WindowPlacement(
    Rect.fromLTWH(10, 10, 900, 600),
    false,
  );

  static Timer? _timer;

  static void loop() {
    if (_timer != null) return;
    WindowPlacement? lastSample;
    var saving = false;
    _timer = Timer.periodic(const Duration(milliseconds: 100), (_) async {
      if (saving) return;
      saving = true;
      try {
        final ratio = _windowPixelRatio;
        final rect = await windowManager.getBounds();
        final maximized = await windowManager.isMaximized();
        if (lastSample?.rect == rect &&
            lastSample?.isMaximized == maximized &&
            lastSample?._devicePixelRatio == ratio) {
          return;
        }
        final sample = WindowPlacement(rect, maximized, ratio);
        if (_isVisible(rect, _workAreas(await _getDisplays(), ratio))) {
          await sample.writeToFile();
        }
        lastSample = sample;
      } finally {
        saving = false;
      }
    });
  }

  static double get _windowPixelRatio =>
      App.isWindows ? windowManager.getDevicePixelRatio() : 1.0;

  static Future<List<Display>> _getDisplays() async {
    try {
      return await screenRetriever.getAllDisplays();
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static List<Rect> _workAreas(List<Display> displays, double windowRatio) {
    final areas = <Rect>[];
    for (final display in displays) {
      final position =
          display.visiblePosition ??
          (displays.length == 1 ? Offset.zero : null);
      if (position == null) continue;
      // Windows 的窗口和显示器分别使用各自的缩放比例。
      final scale = App.isWindows
          ? (display.scaleFactor ?? windowRatio) / windowRatio
          : 1.0;
      final size = display.visibleSize ?? display.size;
      final area = (position * scale) & (size * scale);
      if (area.isFinite && !area.isEmpty) {
        areas.add(area);
      }
    }
    return areas;
  }

  static bool _isVisible(Rect rect, List<Rect> areas) {
    if (!rect.isFinite || rect.isEmpty) return false;
    final titleBar = Rect.fromLTWH(
      rect.left,
      rect.top,
      rect.width,
      _kTitleBarHeight,
    );
    return areas.any((area) {
      final overlap = rect.intersect(area);
      return overlap.width >= 120 &&
          overlap.height >= 80 &&
          titleBar.intersect(area).height >= _kTitleBarHeight / 2;
    });
  }
}

class VirtualWindowFrame extends StatefulWidget {
  const VirtualWindowFrame({super.key, required this.child});

  /// The [child] contained by the VirtualWindowFrame.
  final Widget child;

  @override
  State<StatefulWidget> createState() => _VirtualWindowFrameState();
}

class _VirtualWindowFrameState extends State<VirtualWindowFrame>
    with WindowListener {
  bool _isMaximized = false;
  bool _isFullScreen = false;

  @override
  void initState() {
    windowManager.addListener(this);
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DragToResizeArea(
      enableResizeEdges: (_isMaximized || _isFullScreen) ? [] : null,
      // Linux 的 FlView 可能将透明区域显示为黑色，主题背景需铺满整个窗口。
      child: ColoredBox(
        color: context.colorScheme.surface,
        child: widget.child,
      ),
    );
  }

  @override
  void onWindowMaximize() {
    setState(() {
      _isMaximized = true;
    });
  }

  @override
  void onWindowUnmaximize() {
    setState(() {
      _isMaximized = false;
    });
  }

  @override
  void onWindowEnterFullScreen() {
    setState(() {
      _isFullScreen = true;
    });
  }

  @override
  void onWindowLeaveFullScreen() {
    setState(() {
      _isFullScreen = false;
    });
  }
}

// ignore: non_constant_identifier_names
TransitionBuilder VirtualWindowFrameInit() {
  return (_, Widget? child) {
    return VirtualWindowFrame(child: child!);
  };
}
