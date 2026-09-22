/// Camera Backend - the capture driver seam between [CameraService] and the
/// per-platform camera plugin.
///
/// Windows drives the vendored camera_windows plugin (Media Foundation)
/// through package:camera; macOS drives camera_macos (AVFoundation), because
/// the first-party `camera` federated plugin ships no macOS implementation
/// (android/ios/web only). The two plugins share no API, so everything
/// plugin-shaped lives behind this interface and [CameraService] keeps ALL
/// the platform-neutral behavior: naming, file placement, bookkeeping, the
/// CAM-04 health monitor, and recording salvage.
///
/// Adding a backend must not change [CameraService] - if a new capture API
/// does not fit here, widen this interface rather than branching on
/// [Platform] inside the service.
library;

import 'dart:io';

import 'package:camera/camera.dart' show CameraDescription, ResolutionPreset;
import 'package:flutter/widgets.dart';

import 'camera_backend_macos.dart';
import 'camera_backend_plugin.dart';
import 'camera_frame_tap.dart';

/// Capture configuration handed to a backend on (re)init. Backends apply
/// what their plugin supports and ignore the rest (see
/// [CameraBackend.unsupportedCaptureSettings]).
class CameraCaptureConfig {
  const CameraCaptureConfig({
    this.resolutionPreset = ResolutionPreset.high,
    this.fps,
    this.videoBitrate,
  });

  /// Requested resolution rung. Both plugins take a preset ladder rather
  /// than an exact WxH, so [resolutionPresetFor] maps the configured
  /// resolution onto this.
  final ResolutionPreset resolutionPreset;

  /// Requested capture frame rate, or null for the camera default.
  final int? fps;

  /// Requested encoder bitrate in bits/second, or null for the camera
  /// default.
  final int? videoBitrate;

  @override
  String toString() =>
      'CameraCaptureConfig(${resolutionPreset.name}, fps: $fps, '
      'bitrate: $videoBitrate)';
}

/// One capture driver. Implementations are single-camera and single-use per
/// [init]/[dispose] cycle, exactly like a [CameraController].
abstract class CameraBackend {
  /// Returns the cameras this backend can open, in index order (index 0 is
  /// the default device) - the ordering the `camera.index` setting selects
  /// from.
  Future<List<CameraDescription>> listCameras();

  /// Opens the camera at [cameraIndex] with [config]. Indices past the end
  /// of [listCameras] fall back to 0. Throws when no camera exists or the
  /// device cannot be opened; a partially-opened device must be released
  /// before throwing so a later attempt can succeed.
  Future<void> init(int cameraIndex, CameraCaptureConfig config);

  /// Whether a camera is open and streaming.
  bool get isInitialized;

  /// Whether the open camera has entered an error state (drives CAM-04
  /// auto-reinit).
  bool get hasError;

  /// Whether a recording is in progress.
  bool get isRecordingVideo;

  /// Preview aspect ratio (width / height), or null before init.
  double? get aspectRatio;

  /// Whether a preview frame can be grabbed right now - the gate the UI
  /// uses to decide the camera-scan button is usable.
  bool get canGrabFrames;

  /// Plugin-reported device name of the open camera, or null before init.
  /// On Windows this embeds the DirectShow device path that
  /// `camera_controls.dart` matches on.
  String? get cameraName;

  /// The live preview widget. Callers size it themselves (the caller wraps
  /// this in an [AspectRatio] using [aspectRatio]), so implementations must
  /// not impose their own sizing.
  Widget buildPreview();

  /// Starts recording. [targetPath] is where the caller WANTS the file;
  /// backends that can write there directly should (the parent directory
  /// already exists), and backends that cannot may write anywhere and
  /// report the real location from [stopRecording] - the caller moves it.
  Future<void> startRecording(String targetPath);

  /// Stops recording and returns the path actually written, or null when
  /// the plugin does not report one.
  Future<String?> stopRecording();

  /// Returns the latest preview frame for barcode decoding, or null when
  /// none is available right now (not initialized, preview not running,
  /// plugin absent). Never throws - callers poll this.
  Future<GrabbedFrame?> grabFrame();

  /// Releases the camera. Safe to call when not initialized.
  Future<void> dispose();

  /// Whether `camera_controls.dart`'s exposure/gain/brightness sets work
  /// against this backend's device.
  bool get supportsPictureControls;

  /// Human-readable names of the [CameraCaptureConfig] fields this backend
  /// cannot honor, for the Settings screen's "persisted but not applied"
  /// notes. Empty when everything is applied.
  List<String> get unsupportedCaptureSettings;
}

/// Maps a configured resolution (settings.json video.resolution_width/
/// height, the ecom-py-compatible representation) onto the plugins'
/// [ResolutionPreset] ladder - neither capture backend accepts an exact
/// WxH, so the preset closest to (and covering) the requested height is
/// used.
ResolutionPreset resolutionPresetFor(int width, int height) {
  if (height <= 480) return ResolutionPreset.medium;
  if (height <= 720) return ResolutionPreset.high;
  if (height <= 1080) return ResolutionPreset.veryHigh;
  return ResolutionPreset.ultraHigh;
}

/// Overrides the backend [createCameraBackend] returns (test seam).
@visibleForTesting
CameraBackend Function()? debugCameraBackendFactory;

/// Builds the capture backend for the host platform: camera_macos on macOS,
/// package:camera (camera_windows) everywhere else.
CameraBackend createCameraBackend() {
  final override = debugCameraBackendFactory;
  if (override != null) {
    return override();
  }
  if (Platform.isMacOS) {
    return MacosCameraBackend();
  }
  return PluginCameraBackend();
}
