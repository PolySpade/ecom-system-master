/// Screen orientation the station runs in.
///
/// The app was portrait-only until now (a handheld scanning station). An
/// external monitor is landscape, and a portrait activity placed on one
/// gets letterboxed into a narrow centre column by Android - verified on
/// hardware, see docs/superpowers/specs/2026-09-21-external-monitor-preview-design.md.
/// Running the app landscape makes it fill a 1920x1080 monitor instead.
///
/// The choice is applied in three places that must agree, or the preview
/// comes out stretched or sideways:
///   1. the activity's requested orientation (SystemChrome, from main)
///   2. the camera's capture orientation ([CameraService.captureOrientation])
///   3. the preview's aspect-ratio math (main_screen's preview area)
library;

import 'package:flutter/services.dart';

/// Orientation the app locks itself to.
enum AppOrientation {
  portrait,
  landscape;

  /// Parses the settings.json `app.orientation` value, defaulting to
  /// [portrait] for anything unrecognized.
  static AppOrientation fromName(String? name) {
    return name == 'landscape'
        ? AppOrientation.landscape
        : AppOrientation.portrait;
  }

  /// Operator-facing name for the settings UI.
  String get displayName =>
      this == AppOrientation.landscape ? 'Landscape' : 'Portrait';

  /// The orientations the activity is locked to. Both rotations of the
  /// chosen axis are allowed so the station works either way up, which
  /// matters for a phone sitting in a stand.
  List<DeviceOrientation> get preferredOrientations =>
      this == AppOrientation.landscape
      ? const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]
      : const [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown];

  /// Orientation the camera burns into the recorded file. Must match the
  /// activity orientation or saved videos come out rotated.
  DeviceOrientation get captureOrientation => this == AppOrientation.landscape
      ? DeviceOrientation.landscapeLeft
      : DeviceOrientation.portraitUp;

  /// Whether the sensor's native landscape aspect ratio needs inverting
  /// for this orientation. The camera plugin always reports width/height
  /// in the sensor's native landscape frame, whichever way the phone is
  /// held.
  bool get invertsPreviewAspectRatio => this == AppOrientation.portrait;
}
