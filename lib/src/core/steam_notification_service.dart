// ignore_for_file: invalid_use_of_internal_member, implementation_imports

import 'dart:async';
import 'dart:ffi' hide Size;
import 'dart:io' show Platform;

import 'package:ffi/ffi.dart';
import 'package:flutter/src/widgets/_window.dart';
import 'package:flutter/src/widgets/_window_win32.dart' hide HWND;
import 'package:flutter/widgets.dart';
import 'package:win32/win32.dart';
import 'package:window_decoration/window_decoration.dart';

import '../config/notification_config.dart';
import '../config/notification_position.dart';
import '../config/stack_corners.dart';
import '../models/notification.dart';
import '../theme/steam_colors.dart';
import '../windows/notification_delegate.dart';
import 'notification_manager.dart' show NotificationBuilder;
import 'work_area.dart';

/// Runtime entry for a single live notification in the stack.
class ActiveNotificationEntry {
  ActiveNotificationEntry({
    required this.notification,
  });

  final SteamNotification notification;
  Timer? dismissTimer;

  /// Dismissed and playing its exit animation. It keeps its slot until the
  /// stack settles, so the window doesn't shrink under the animation.
  bool exiting = false;

  void cancelTimer() {
    dismissTimer?.cancel();
    dismissTimer = null;
  }
}

/// Singleton that owns notification state for the whole app lifecycle.
///
/// All active notifications share a single OS window that grows/shrinks
/// based on [SteamNotificationConfig.stackCapacity]. The window is
/// positioned inside the work area (excluding the Windows taskbar).
///
/// Render the stack either by keeping a [NotificationManager] in the
/// tree, or by placing `SteamNotifications.buildNotificationViews()`
/// into a root-level [ViewCollection].
class SteamNotificationService extends ChangeNotifier {
  SteamNotificationService._();

  static final SteamNotificationService instance =
      SteamNotificationService._();

  SteamNotificationConfig _config = const SteamNotificationConfig();
  final List<ActiveNotificationEntry> _activeNotifications = [];
  WindowController? _stackController;
  NotificationBuilder? _notificationBuilder;
  Timer? _settleTimer;
  bool _revealed = false;

  SteamNotificationConfig get config => _config;

  NotificationBuilder? get notificationBuilder => _notificationBuilder;

  List<ActiveNotificationEntry> get activeNotifications =>
      List.unmodifiable(_activeNotifications.where((e) => !e.exiting));

  int get activeCount => _activeNotifications.where((e) => !e.exiting).length;

  /// Entries laid out in the stack window, including ones still playing
  /// their exit animation.
  List<ActiveNotificationEntry> get stackEntries =>
      List.unmodifiable(_activeNotifications);

  /// Whether the stack window has painted and is on screen. Entry
  /// animations wait for it so they aren't spent while it is hidden.
  bool get revealed => _revealed;

  /// Controller of the stack window, or `null` when no notifications
  /// are currently visible. Exposed so the root [ViewCollection]
  /// builder can render the window.
  WindowController? get stackController => _stackController;

  void configure(SteamNotificationConfig config) {
    _config = config;
    notifyListeners();
  }

  void setNotificationBuilder(NotificationBuilder? builder) {
    _notificationBuilder = builder;
    notifyListeners();
  }

  Future<void> show(SteamNotification notification) async {
    // Capture before any window work, so the toast itself can't be the
    // sampled foreground.
    final foreground = _foregroundWindow();

    // Drop notifications while a fullscreen app is active: creating the
    // toast window would steal foreground and minimise an exclusive-
    // fullscreen game, and it can't be shown over one anyway.
    if (_isFullscreenActive(foreground)) return;

    final previousSlots = _activeNotifications.length;

    // Hand the slots of exiting entries to the new one rather than growing
    // the window now and shrinking it again once they finish.
    _settleTimer?.cancel();
    _activeNotifications.removeWhere((e) => e.exiting);

    if (_activeNotifications.length >= _config.stackCapacity) {
      final dropped = _activeNotifications.removeAt(0);
      dropped.cancelTimer();
      dropped.notification.onDismiss?.call();
    }

    final entry = ActiveNotificationEntry(notification: notification);
    _activeNotifications.add(entry);
    _scheduleAutoDismiss(entry);

    notifyListeners();

    if (_stackController == null) {
      await _createStackWindow(foreground);
    } else if (_activeNotifications.length != previousSlots) {
      await _updateStackWindow(foreground);
    }
  }

  void dismiss(String id) {
    final index = _activeNotifications.indexWhere(
      (n) => n.notification.id == id && !n.exiting,
    );
    if (index == -1) return;

    _beginExit(_activeNotifications[index]);
    notifyListeners();
    _scheduleSettle();
  }

  void dismissAll() {
    final live = _activeNotifications.where((e) => !e.exiting).toList();
    if (live.isEmpty) return;

    live.forEach(_beginExit);
    notifyListeners();
    _scheduleSettle();
  }

  void _beginExit(ActiveNotificationEntry entry) {
    entry
      ..cancelTimer()
      ..exiting = true;
    entry.notification.onDismiss?.call();
  }

  void _scheduleSettle() {
    _settleTimer?.cancel();
    _settleTimer = Timer(_config.exitDuration, _settle);
  }

  /// Drops exited entries and fits the window to what is left.
  void _settle() {
    final before = _activeNotifications.length;
    _activeNotifications.removeWhere((e) => e.exiting);
    if (_activeNotifications.isEmpty) {
      _destroyStackWindow();
      return;
    }
    if (_activeNotifications.length == before) return;

    notifyListeners();
    _updateStackWindow(_foregroundWindow());
  }

  Future<void> _createStackWindow(HWND? foreground) async {
    if (_resolveGeometry() == null) return;

    // Defer native Win32 calls to the next event loop turn so they don't
    // re-enter the scheduler during a post-frame callback. Creating the
    // window pumps a nested frame, so the constructor defers too.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Timer.run(() async {
        // State can change while deferred: bail if a window now exists
        // or everything was dismissed, and re-resolve geometry.
        if (_stackController != null) return;
        final geometry = _resolveGeometry();
        if (geometry == null) return;

        final controller = WindowController(
          size:
              Platform.isWindows ? geometry.creationSize : geometry.logicalSize,
          title: '',
          delegate: NotificationWindowDelegate(
            onDestroyed: _handleWindowDestroyed,
          ),
        );

        if (controller is! WindowControllerWin32) {
          _stackController = controller;
          notifyListeners();

          // Let the new view paint before `_configureDecoratedWindow` calls
          // `show()`, otherwise the window is revealed unpainted.
          await WidgetsBinding.instance.endOfFrame;

          if (!identical(_stackController, controller)) return;
          await _configureDecoratedWindow(controller, geometry);
          _reveal(controller);
          return;
        }

        final hwnd = _preparePopup(controller, geometry, foreground);
        _stackController = controller;
        notifyListeners();

        // The first frame paints the new view; the second lets it reach
        // the screen before the window is uncloaked.
        await WidgetsBinding.instance.endOfFrame;
        await WidgetsBinding.instance.endOfFrame;

        if (!identical(_stackController, controller)) return;
        _setCloaked(hwnd, cloaked: false);
        _reveal(controller);
      });
    });

    // With every app window minimized or closed, the engine reports the
    // app hidden and stops frames, so the callback above would wait until
    // a window comes back. The popup counts as visible once it exists,
    // which starts frames again.
    if (!WidgetsBinding.instance.framesEnabled) {
      WidgetsBinding.instance.scheduleForcedFrame();
    }
  }

  void _reveal(WindowController controller) {
    if (!identical(_stackController, controller)) return;
    _revealed = true;
    notifyListeners();
  }

  /// Turns the regular window the engine created into a borderless popup
  /// that never takes focus, and places it before its first frame.
  HWND _preparePopup(
    WindowControllerWin32 controller,
    _StackGeometry geometry,
    HWND? foreground,
  ) {
    controller.addWindowsMessageHandler(_handleStackMessage);
    final hwnd = HWND(controller.windowHandle);
    SetWindowLongPtr(hwnd, GWL_STYLE, WS_POPUP);
    SetWindowLongPtr(hwnd, GWL_EXSTYLE, WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE);
    _applyCorners(hwnd);
    _applyBounds(hwnd, geometry, foreground, SWP_FRAMECHANGED);

    // The engine shows the window with SW_SHOWNORMAL on its first frame,
    // which activates it despite WS_EX_NOACTIVATE. Showing it cloaked
    // first turns that call into a no-op.
    _setCloaked(hwnd, cloaked: true);
    ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    return hwnd;
  }

  int? _handleStackMessage(HWND hwnd, int message, int wParam, int lParam) {
    switch (message) {
      case WM_MOUSEACTIVATE:
        return _kMaNoActivate;
      case WM_DPICHANGED:
        // Keep the bounds computed for the new scale rather than the
        // system's suggestion, and make the view pick the scale up.
        _refreshViewScale(hwnd);
        Timer.run(() => _updateStackWindow(_foregroundWindow()));
        return 0;
      case WM_DISPLAYCHANGE:
        Timer.run(() => _updateStackWindow(_foregroundWindow()));
      case WM_SETTINGCHANGE when wParam == SPI_SETWORKAREA:
        Timer.run(() => _updateStackWindow(_foregroundWindow()));
    }
    return null;
  }

  /// Resends WM_SIZE to the Flutter view: the engine only reads the view's
  /// scale on resize, which ran before the window's scale changed.
  void _refreshViewScale(HWND hwnd) {
    final className = 'FlutterView'.toNativeUtf16();
    final rect = calloc<RECT>();
    try {
      final view = FindWindowEx(hwnd, null, PCWSTR(className), null).value;
      if (view.isNull || !GetClientRect(view, rect).value) return;
      final width = rect.ref.right - rect.ref.left;
      final height = rect.ref.bottom - rect.ref.top;
      SendMessage(view, WM_SIZE, const WPARAM(0), LPARAM(height << 16 | width));
    } finally {
      calloc
        ..free(className)
        ..free(rect);
    }
  }

  void _applyCorners(HWND hwnd) {
    final value = calloc<Uint32>();
    try {
      value.value = switch (_config.stackCorners) {
        StackCorners.square => DWMWCP_DONOTROUND,
        StackCorners.round => DWMWCP_ROUND,
        StackCorners.roundSmall => DWMWCP_ROUNDSMALL,
      };
      DwmSetWindowAttribute(
        hwnd,
        DWMWA_WINDOW_CORNER_PREFERENCE,
        value,
        sizeOf<Uint32>(),
      );
      final border = _config.stackBorderColor;
      if (border != null) {
        value.value =
            (border.b * 255).round() << 16 |
            (border.g * 255).round() << 8 |
            (border.r * 255).round();
        DwmSetWindowAttribute(
          hwnd,
          DWMWA_BORDER_COLOR,
          value,
          sizeOf<Uint32>(),
        );
      }
    } on WindowsException {
      // Windows 10 has neither attribute; corners stay square.
    } finally {
      calloc.free(value);
    }
  }

  void _setCloaked(HWND hwnd, {required bool cloaked}) {
    final value = calloc<Int32>()..value = cloaked ? TRUE : FALSE;
    try {
      DwmSetWindowAttribute(hwnd, DWMWA_CLOAK, value, sizeOf<Int32>());
    } on WindowsException {
      // Without composition the window is shown uncloaked.
    } finally {
      calloc.free(value);
    }
  }

  /// Moves and resizes the stack in one call so its edge and content never
  /// drift apart, and re-evaluates topmost against the live foreground.
  void _applyBounds(
    HWND hwnd,
    _StackGeometry geometry,
    HWND? foreground, [
    SET_WINDOW_POS_FLAGS flags = const SET_WINDOW_POS_FLAGS(0),
  ]) {
    // Resize right after a composition so the redrawn frame lands in the
    // same refresh as the new bounds instead of one stale frame later.
    try {
      DwmFlush();
    } on WindowsException {
      // Composition is off; nothing to line up with.
    }
    SetWindowPos(
      hwnd,
      _isFullscreenActive(foreground) ? HWND_NOTOPMOST : HWND_TOPMOST,
      geometry.left,
      geometry.top,
      geometry.width,
      geometry.height,
      SET_WINDOW_POS_FLAGS(SWP_NOACTIVATE | flags),
    );
  }

  Future<void> _updateStackWindow(HWND? foreground) async {
    final controller = _stackController;
    if (controller == null) return;

    final geometry = _resolveGeometry();
    if (geometry == null) return;

    try {
      if (controller is WindowControllerWin32) {
        _applyBounds(HWND(controller.windowHandle), geometry, foreground);
        return;
      }
      final window = DecoratedWindow.forController(controller);
      controller.setSize(geometry.logicalSize);
      controller.setConstraints(BoxConstraints.tight(geometry.logicalSize));
      await window?.setPosition(geometry.physicalPosition);
    } on StateError {
      // Window was destroyed concurrently; nothing to update.
    }
  }

  /// Configures the stack window off Windows through window_decoration.
  Future<void> _configureDecoratedWindow(
    WindowController controller,
    _StackGeometry geometry,
  ) async {
    try {
      controller.enableDecoratedWindow();
      controller.setSize(geometry.logicalSize);
      final window = DecoratedWindow.forController(controller);
      await window?.setNoActivate(enabled: true);
      if (!identical(_stackController, controller)) return;
      await window?.setPosition(geometry.physicalPosition);
      if (!identical(_stackController, controller)) return;
      controller.setConstraints(BoxConstraints.tight(geometry.logicalSize));
      await window?.setBackgroundColor(SteamColors.surface);
      if (!identical(_stackController, controller)) return;
      await window?.setSkipTaskbar(skip: true);
      if (!identical(_stackController, controller)) return;
      await window?.setAlwaysOnTop(alwaysOnTop: true);
      if (!identical(_stackController, controller)) return;
      await window?.show();
    } on StateError {
      // Window was destroyed concurrently; nothing to configure.
    }
  }

  void _destroyStackWindow() {
    _settleTimer?.cancel();
    _revealed = false;
    _stackController?.destroy();
    _stackController = null;
    notifyListeners();
  }

  /// The current foreground window, or `null` off Windows.
  HWND? _foregroundWindow() =>
      Platform.isWindows ? GetForegroundWindow() : null;

  /// Whether a fullscreen app is active — shell state (exclusive-mode /
  /// presentation) or a foreground window-rect (borderless) check.
  bool _isFullscreenActive(HWND? foreground) =>
      _isShellInFullscreenState() || _isWindowFullscreen(foreground);

  /// Whether the Windows shell reports a state where a topmost toast
  /// would be disruptive (fullscreen app, exclusive-mode Direct3D game,
  /// presentation mode, or a full-screen Store app) via
  /// `SHQueryUserNotificationState`. This is the authoritative way to
  /// detect legacy exclusive-mode Direct3D fullscreen and presentation
  /// mode, which a window-rect comparison cannot see reliably.
  ///
  /// Returns `false` off Windows or if the query fails — callers also run
  /// the rect-based [_isWindowFullscreen] as a fallback.
  bool _isShellInFullscreenState() {
    if (!Platform.isWindows) return false;

    final statePtr = calloc<Int32>();
    try {
      // Non-zero HRESULT means the query failed; treat as "not fullscreen"
      // and let the rect fallback decide.
      if (_shQueryUserNotificationState(statePtr) != 0) return false;
      final state = statePtr.value;
      return state == _qunsBusy ||
          state == _qunsRunningD3dFullScreen ||
          state == _qunsPresentationMode ||
          state == _qunsApp;
    } on Object {
      // shell32 binding/look-up failure must never break notifications;
      // degrade to the rect-based fallback instead.
      return false;
    } finally {
      calloc.free(statePtr);
    }
  }

  /// Whether [hwnd] covers its entire monitor — our proxy for a
  /// fullscreen app (exclusive or borderless). Used to suppress
  /// always-on-top so the notification stack never forces a
  /// fullscreen game to minimise or drop out of exclusive mode.
  ///
  /// Returns `false` off Windows, for a null/zero handle, and for the
  /// shell/desktop (which legitimately span the monitor when nothing
  /// is fullscreen).
  bool _isWindowFullscreen(HWND? hwnd) {
    if (!Platform.isWindows || hwnd == null || hwnd.address == 0) return false;
    if (hwnd == GetShellWindow() || hwnd == GetDesktopWindow()) return false;

    final windowRect = calloc<RECT>();
    final monitorInfo = calloc<MONITORINFO>();
    try {
      if (!GetWindowRect(hwnd, windowRect).value) return false;
      final monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      monitorInfo.ref.cbSize = sizeOf<MONITORINFO>();
      if (!GetMonitorInfo(monitor, monitorInfo)) return false;

      final w = windowRect.ref;
      final m = monitorInfo.ref.rcMonitor;
      return w.left <= m.left &&
          w.top <= m.top &&
          w.right >= m.right &&
          w.bottom >= m.bottom;
    } finally {
      calloc
        ..free(windowRect)
        ..free(monitorInfo);
    }
  }

  void _handleWindowDestroyed() {
    _settleTimer?.cancel();
    _revealed = false;
    _stackController = null;
    for (final active in _activeNotifications) {
      active.cancelTimer();
    }
    _activeNotifications.clear();
    notifyListeners();
  }

  _StackGeometry? _resolveGeometry() {
    if (_activeNotifications.isEmpty) return null;

    final resolver =
        _config.workAreaResolver ?? WorkAreaResolver.defaultForPlatform();
    final workArea = resolver.resolve();
    final dpr = workArea.devicePixelRatio;

    final slots = _activeNotifications.length.clamp(1, _config.stackCapacity);
    final insets = _config.stackBorderInsets;
    final margin = _config.margin;
    final logicalSize = Size(
      _config.defaultWidth + insets.horizontal,
      slots * _slotHeight() + insets.vertical,
    );

    // Whole physical pixels measured from the work-area edges, so the
    // window never pokes past them at any scale.
    final width = (logicalSize.width * dpr).ceil();
    final height = (logicalSize.height * dpr).ceil();
    final left = switch (_config.position) {
      NotificationPosition.bottomRight ||
      NotificationPosition.topRight =>
        workArea.right.round() - (margin.right * dpr).round() - width,
      NotificationPosition.bottomLeft ||
      NotificationPosition.topLeft =>
        workArea.left.round() + (margin.left * dpr).round(),
    };
    final top = switch (_config.position) {
      NotificationPosition.bottomRight ||
      NotificationPosition.bottomLeft =>
        workArea.bottom.round() - (margin.bottom * dpr).round() - height,
      NotificationPosition.topRight ||
      NotificationPosition.topLeft =>
        workArea.top.round() + (margin.top * dpr).round(),
    };

    return _StackGeometry(
      logicalSize: logicalSize,
      devicePixelRatio: dpr,
      left: left,
      top: top,
      width: width,
      height: height,
    );
  }

  double _slotHeight() => _config.messageHeight;

  void _scheduleAutoDismiss(ActiveNotificationEntry active) {
    final duration = active.notification.duration ?? _config.defaultDuration;
    active.dismissTimer = Timer(duration, () {
      dismiss(active.notification.id);
    });
  }

  /// Resolves which slot indices are occupied for a given active count.
  ///
  /// Bottom-anchored positions grow upward (newest always at the
  /// bottom slot, existing shift up):
  ///   k=1, C=3 → [2]           (bottom only)
  ///   k=2, C=3 → [1, 2]        (middle + bottom)
  ///   k=3, C=3 → [0, 1, 2]     (full stack)
  ///
  /// Top-anchored positions grow downward (newest at the bottom of
  /// the current stack, anchor fixed at top):
  ///   k=1, C=3 → [0]
  ///   k=2, C=3 → [0, 1]
  ///   k=3, C=3 → [0, 1, 2]
  static List<int> slotsForCount(
    int k,
    int capacity,
    NotificationPosition position,
  ) {
    if (k <= 0) return const [];
    final visible = k >= capacity ? capacity : k;
    final start = switch (position) {
      NotificationPosition.bottomRight ||
      NotificationPosition.bottomLeft =>
        capacity - visible,
      NotificationPosition.topRight || NotificationPosition.topLeft => 0,
    };
    return [for (var i = start; i < start + visible; i++) i];
  }
}

class _StackGeometry {
  const _StackGeometry({
    required this.logicalSize,
    required this.devicePixelRatio,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  /// Size of the stack content in logical pixels.
  final Size logicalSize;
  final double devicePixelRatio;

  /// Window bounds in physical pixels.
  final int left;
  final int top;
  final int width;
  final int height;

  Offset get physicalPosition => Offset(left.toDouble(), top.toDouble());

  /// Logical size to create the window with on Windows. The engine
  /// truncates logical × scale, so the extra half pixel lands it exactly on
  /// [width] × [height] and the first placement doesn't resize the view.
  Size get creationSize => Size(
        (width + 0.5) / devicePixelRatio,
        (height + 0.5) / devicePixelRatio,
      );
}

// `MA_NOACTIVATE` is not exported by the win32 package.
const int _kMaNoActivate = 3;

// `SHQueryUserNotificationState` reports the shell's global notification
// state (including legacy exclusive-mode Direct3D fullscreen). It lives in
// shell32.dll but isn't exposed by package:win32, so we bind it directly.
// Lazily initialised — never touched off Windows.
final DynamicLibrary _shell32 = DynamicLibrary.open('shell32.dll');

final int Function(Pointer<Int32>) _shQueryUserNotificationState =
    _shell32.lookupFunction<Int32 Function(Pointer<Int32>),
        int Function(Pointer<Int32>)>('SHQueryUserNotificationState');

// QUERY_USER_NOTIFICATION_STATE values where a topmost toast would be
// disruptive, so we don't float the stack over them: a full-screen app,
// an exclusive-mode Direct3D game, Windows presentation mode, or a
// full-screen Store app.
const int _qunsBusy = 2; // a full-screen application is running
const int _qunsRunningD3dFullScreen = 3; // exclusive-mode Direct3D fullscreen
const int _qunsPresentationMode = 4; // presentation settings turned on
const int _qunsApp = 7; // Windows Store app running full-screen
