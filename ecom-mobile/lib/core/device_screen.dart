/// Device screen control - holds the display awake while the app is in use.
///
/// A packing station sits idle between scans; the system display timeout
/// would otherwise turn the screen off, which pauses the app and makes the
/// OS revoke camera access, killing an in-progress recording. On Android
/// this wraps the host activity's FLAG_KEEP_SCREEN_ON (see MainActivity.kt,
/// no WAKE_LOCK permission involved); on iOS it disables the idle timer
/// (see AppDelegate.swift).
library;

import 'dart:io';

import 'package:flutter/services.dart';

/// Thin wrapper over the `com.ecom.ecom_mobile/device` method channel.
class DeviceScreen {
  /// Visible for tests: swap in a mock channel handler.
  static const MethodChannel channel =
      MethodChannel('com.ecom.ecom_mobile/device');

  /// Whether the keep-awake flag is currently requested.
  static bool get keepScreenOn => _keepScreenOn;
  static bool _keepScreenOn = false;

  /// Requests (or releases) the keep-screen-awake flag. Never throws - on
  /// a host VM or a platform without the channel this is a no-op, because
  /// failing to hold the screen awake must not break recording.
  static Future<void> setKeepScreenOn(bool enabled) async {
    _keepScreenOn = enabled;
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      await channel.invokeMethod<void>(
        'setKeepScreenOn',
        <String, Object?>{'enabled': enabled},
      );
    } on MissingPluginException {
      // Host VM / widget tests: no platform side registered.
    } on PlatformException {
      // Window flag could not be applied; recording is unaffected.
    }
  }
}
