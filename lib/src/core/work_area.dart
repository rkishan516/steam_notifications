import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart';
import 'package:win32/win32.dart';

/// Usable region of a display in physical pixels.
///
/// On Windows this excludes the taskbar; on other platforms it currently
/// matches the full display rect.
class WorkAreaRect {
  const WorkAreaRect({
    required this.origin,
    required this.size,
    required this.devicePixelRatio,
  });

  final Offset origin;
  final Size size;
  final double devicePixelRatio;

  double get left => origin.dx;
  double get top => origin.dy;
  double get right => origin.dx + size.width;
  double get bottom => origin.dy + size.height;
}

/// Resolves the work-area rectangle of the primary display.
///
/// Hosts can inject a custom implementation via
/// [SteamNotificationConfig.workAreaResolver] — e.g. to anchor
/// notifications to a non-primary monitor.
abstract class WorkAreaResolver {
  const WorkAreaResolver();

  /// Default resolver for the current platform.
  factory WorkAreaResolver.defaultForPlatform() {
    if (Platform.isWindows) {
      return const _Win32WorkAreaResolver();
    }
    return const _DisplaySizeWorkAreaResolver();
  }

  WorkAreaRect resolve();
}

class _DisplaySizeWorkAreaResolver extends WorkAreaResolver {
  const _DisplaySizeWorkAreaResolver();

  @override
  WorkAreaRect resolve() {
    final display = WidgetsBinding.instance.platformDispatcher.displays.first;
    return WorkAreaRect(
      origin: Offset.zero,
      size: display.size,
      devicePixelRatio: display.devicePixelRatio,
    );
  }
}

/// Resolves the primary monitor's work area and scale.
///
/// The scale must come from the same monitor as the work area: Flutter
/// lists displays in enumeration order, so its first display can be another
/// monitor with a different scale.
class _Win32WorkAreaResolver extends WorkAreaResolver {
  const _Win32WorkAreaResolver();

  @override
  WorkAreaRect resolve() {
    final origin = calloc<POINT>();
    final info = calloc<MONITORINFO>()..ref.cbSize = sizeOf<MONITORINFO>();
    final dpiX = calloc<Uint32>();
    final dpiY = calloc<Uint32>();
    try {
      final monitor = MonitorFromPoint(origin.ref, MONITOR_DEFAULTTOPRIMARY);
      if (!GetMonitorInfo(monitor, info)) {
        return const _DisplaySizeWorkAreaResolver().resolve();
      }
      GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, dpiX, dpiY);
      final r = info.ref.rcWork;
      return WorkAreaRect(
        origin: Offset(r.left.toDouble(), r.top.toDouble()),
        size: Size(
          (r.right - r.left).toDouble(),
          (r.bottom - r.top).toDouble(),
        ),
        devicePixelRatio: dpiX.value / 96,
      );
    } on WindowsException {
      return const _DisplaySizeWorkAreaResolver().resolve();
    } finally {
      calloc
        ..free(origin)
        ..free(info)
        ..free(dpiX)
        ..free(dpiY);
    }
  }
}
