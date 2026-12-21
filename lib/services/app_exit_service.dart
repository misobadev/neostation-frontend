import 'dart:io';

import 'package:flutter/services.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:window_manager/window_manager.dart';

/// Quits NeoStation the way the window's own close button does.
///
/// On desktop, `exit()` must not be the first resort. On Windows it is
/// `ExitProcess`: it kills every other thread, then lets the native plugins
/// tear themselves down under the loader lock. SoLoud's audio device waits on a
/// thread that no longer exists, so the main thread blocks forever and Windows
/// reports the app as not responding (Confirm Exit froze for this reason).
/// Closing the window instead runs the host's WM_CLOSE handling, the same path
/// as the title-bar button: the framework is asked first (see
/// `AppLifecycleHandler`), then the engine and its plugins shut down in order.
class AppExitService {
  AppExitService._();

  static final _log = LoggerService.instance;

  /// Test seams. [closeWindow] returns whether it started the shutdown.
  static bool Function() closeWindow = _closeCurrentWindow;
  static Future<void> Function() popAndroid = SystemNavigator.pop;
  static void Function(int code) hardExit = exit;
  static bool Function() isAndroid = () => Platform.isAndroid;

  /// Leaves the app. On Android this pops the activity; on desktop it closes
  /// the window and only falls back to a hard exit when nothing else can.
  static Future<void> quit() async {
    if (isAndroid()) {
      await popAndroid();
      return;
    }

    if (closeWindow()) return;

    _log.w('AppExitService: no graceful quit available, exiting directly');
    hardExit(0);
  }

  static bool _closeCurrentWindow() {
    try {
      return WindowManager.instance.getCurrent()?.close() ?? false;
    } catch (e) {
      _log.w('AppExitService: closing the window failed: $e');
      return false;
    }
  }

  static void resetForTesting() {
    closeWindow = _closeCurrentWindow;
    popAndroid = SystemNavigator.pop;
    hardExit = exit;
    isAndroid = () => Platform.isAndroid;
  }
}
