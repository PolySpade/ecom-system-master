/// Plugin Camera Backend - package:camera (camera_windows) capture driver.
///
/// The production Windows path: the vendored camera_windows plugin's Media
/// Foundation CaptureEngine owns capture/encoding, and this class only
/// drives its start/stop API. Preview frames for the barcode scanner come
/// from the vendored plugin's "ECOM PATCH(frame-tap)" channel via
/// [CameraFrameTap].
///
/// This is the behavior [CameraService] shipped with before the macOS port;
/// it was moved here unchanged so the Windows build keeps driving exactly
/// the same plugin calls in the same order.
library;

import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';

import 'camera_backend.dart';
import 'camera_frame_tap.dart';

/// [CameraBackend] over package:camera. Windows (and any future platform
/// with a `camera` implementation) uses this.
class PluginCameraBackend implements CameraBackend {
  PluginCameraBackend({CameraFrameTap? frameTap})
      : _frameTap = frameTap ?? CameraFrameTap();

  final CameraFrameTap _frameTap;

  CameraController? _controller;
  String? _cameraName;

  @override
  Future<List<CameraDescription>> listCameras() => availableCameras();

  @override
  Future<void> init(int cameraIndex, CameraCaptureConfig config) async {
    final cameras = await availableCameras();
    if (cameras.isEmpty) {
      throw StateError('No cameras available');
    }
    final index = cameraIndex < cameras.length ? cameraIndex : 0;
    final description = cameras[index];

    final controller = CameraController(
      description,
      config.resolutionPreset,
      enableAudio: false,
      fps: config.fps,
      videoBitrate: config.videoBitrate,
    );
    try {
      await controller.initialize();
    } catch (_) {
      // camera_windows keeps the native camera registered even when
      // initialize() fails partway (create succeeded, start failed).
      // Dispose the failed controller to free the device id - otherwise
      // every later attempt fails with "Camera with given device id
      // already exists" until the app is restarted.
      try {
        await controller.dispose();
      } catch (_) {
        // Disposal of a half-open device is best-effort.
      }
      rethrow;
    }
    _controller = controller;
    _cameraName = description.name;
  }

  @override
  bool get isInitialized => _controller?.value.isInitialized ?? false;

  @override
  bool get hasError => _controller?.value.hasError ?? false;

  @override
  bool get isRecordingVideo => _controller?.value.isRecordingVideo ?? false;

  @override
  double? get aspectRatio =>
      _controller?.value.isInitialized == true
          ? _controller!.value.aspectRatio
          : null;

  @override
  bool get canGrabFrames => _cameraId != null;

  /// Plugin camera id, or null when it is absent/invalid - the frame tap is
  /// keyed on it.
  int? get _cameraId {
    final id = _controller?.cameraId;
    return (id == null || id < 0) ? null : id;
  }

  @override
  String? get cameraName => _cameraName;

  @override
  Widget buildPreview() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return const SizedBox.shrink();
    }
    return CameraPreview(controller);
  }

  /// Ignores [targetPath]: camera_windows chooses its own output file and
  /// reports it from [stopRecording], which [CameraService] then moves.
  @override
  Future<void> startRecording(String targetPath) async {
    final controller = _controller;
    if (controller == null) {
      throw StateError('Camera not initialized');
    }
    await controller.startVideoRecording();
  }

  @override
  Future<String?> stopRecording() async {
    final controller = _controller;
    if (controller == null) {
      throw StateError('Camera not initialized');
    }
    final xfile = await controller.stopVideoRecording();
    return xfile.path;
  }

  @override
  Future<GrabbedFrame?> grabFrame() async {
    final id = _cameraId;
    if (id == null) return null;
    return _frameTap.grabFrame(id);
  }

  @override
  Future<void> dispose() async {
    final controller = _controller;
    _controller = null;
    _cameraName = null;
    await controller?.dispose();
  }

  @override
  bool get supportsPictureControls => true;

  @override
  List<String> get unsupportedCaptureSettings => const [];
}
