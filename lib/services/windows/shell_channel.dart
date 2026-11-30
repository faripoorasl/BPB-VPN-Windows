import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../state/app_state.dart';
import 'windows_vpn.dart';

/// The runner's tray menu asked the app to exit ("bpb/shell", flutter_window.cpp):
/// disconnect (restores the system routes/proxy and stops the service and the
/// tunnel cores it runs), then quit. A watchdog in Win32Window quits anyway if
/// this never answers.
class ShellChannel {
  /// Registers the "exitRequested" handler; a no-op off Windows.
  static void init(AppState state) {
    if (!Platform.isWindows) return;
    const channel = MethodChannel('bpb/shell');
    channel.setMethodCallHandler((call) async {
      if (call.method == 'exitRequested') {
        unawaited(_exitApp());
      }
      return null;
    });
  }

  static Future<void> _exitApp() async {
    // stopVpn shuts the service down as well, so every process the app started
    // is gone when the app is (the runner's job object is the backstop).
    try {
      await WindowsVpnChannel.appExiting(stopVpn: true)
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
    exit(0);
  }
}
