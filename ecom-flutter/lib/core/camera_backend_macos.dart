/// macOS Camera Backend - camera_macos (AVFoundation) capture driver.
///
/// The first-party `camera` plugin has no macOS implementation, so the macOS
/// build drives camera_macos instead. Differences from the Windows backend,
/// all of them absorbed here rather than in [CameraService]:
///
/// - The plugin writes the recording to a path we choose, so there is no
///   post-stop file move (the Windows plugin picks its own temp file).
/// - Preview is a raw [Texture] on the plugin's texture id, not
///   `CameraPreview`.
/// - Barcode frames come from the plugin's image-stream event channel, not a
///   pull-based frame tap, so [grabFrame] keeps the most recent streamed
///   frame and starts/stops the stream on demand ([_streamIdleTimeout]) -
///   the stream pushes full BGRA frames at preview rate, which is far too
///   much traffic to leave running while nobody is scanning.
/// - AVFoundation frames can be row-padded (bytesPerRow > width * 4), so
///   rows are repacked before handing a [GrabbedFrame] to the decoder,
///   which assumes tightly-packed BGRA.
/// - Exposure/gain/brightness are Windows-only (DirectShow); this backend
///   reports them unsupported and the Settings screen says so.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:camera/camera.dart' show CameraDescription, CameraLensDirection;
import 'package:camera/camera.dart' show ResolutionPreset;
import 'package:camera_macos/camera_macos.dart';
import 'package:flutter/widgets.dart';

import 'camera_backend.dart';
import 'camera_frame_tap.dart';

/// Maps the shared [ResolutionPreset] ladder onto camera_macos'
/// [PictureResolution] ladder by actual pixel height, NOT by enum name:
/// `ResolutionPreset.medium` is 480p, whose camera_macos equivalent is
/// `PictureResolution.low` (640x480), not `.medium` (960x540).
PictureResolution macosResolutionFor(ResolutionPreset preset) {
  switch (preset) {
    case ResolutionPreset.low: // 240p -> smallest available
    case ResolutionPreset.medium: // 480p
      return PictureResolution.low; // 640x480
    case ResolutionPreset.high: // 720p
      return PictureResolution.high; // 1280x720
    case ResolutionPreset.veryHigh: // 1080p
      return PictureResolution.veryHigh; // 1920x1080
    case ResolutionPreset.ultraHigh: // 2160p
      return PictureResolution.ultraHigh; // 3840x2160
    case ResolutionPreset.max:
      return PictureResolution.max;
  }
}

/// Repacks a possibly row-padded BGRA buffer into a tightly-packed one
/// (`bytesPerRow == width * 4`), which is what `barcode_decoder.dart`
/// assumes. Returns [bytes] unchanged when it is already tight, and null
/// when the buffer is too short to hold the claimed image.
Uint8List? packBgraRows(
  Uint8List bytes,
  int width,
  int height,
  int bytesPerRow,
) {
  if (width <= 0 || height <= 0) return null;
  final tightRow = width * 4;
  if (bytesPerRow < tightRow) return null;
  if (bytes.length < bytesPerRow * height) return null;
  if (bytesPerRow == tightRow) return bytes;

  final packed = Uint8List(tightRow * height);
  for (var y = 0; y < height; y++) {
    packed.setRange(
      y * tightRow,
      y * tightRow + tightRow,
      bytes,
      y * bytesPerRow,
    );
  }
  return packed;
}

/// camera_macos device -> the `camera` package's description type, so the
/// Settings screen's camera dropdown stays backend-agnostic.
///
/// The name is `"<label> <deviceId>"`, mirroring camera_windows'
/// name-embeds-device-path convention: it lets an operator tell two
/// identical models apart, and the Settings dropdown's display helper
/// already trims everything from `' <'` onward.
CameraDescription cameraDescriptionForMacosDevice(CameraMacOSDevice device) {
  final label = (device.localizedName?.isNotEmpty ?? false)
      ? device.localizedName!
      : device.deviceId;
  return CameraDescription(
    name: '$label <${device.deviceId}>',
    lensDirection: CameraLensDirection.external,
    sensorOrientation: 0,
  );
}

/// [CameraBackend] over camera_macos.
class MacosCameraBackend implements CameraBackend {
  MacosCameraBackend({CameraMacOSPlatform? platform})
      : _platform = platform ?? CameraMacOS.instance;

  final CameraMacOSPlatform _platform;

  /// How long after the last [grabFrame] call the image stream is torn down.
  /// Comfortably longer than CameraBarcodeScanner's 250ms poll interval, so
  /// an armed scanner keeps the stream alive and a disarmed one releases it.
  static const Duration _streamIdleTimeout = Duration(seconds: 2);

  CameraMacOSController? _controller;
  int? _textureId;
  Size? _previewSize;
  String? _cameraName;
  bool _initialized = false;

  bool _streaming = false;
  Timer? _streamIdleTimer;
  GrabbedFrame? _latestFrame;

  @override
  Future<List<CameraDescription>> listCameras() async {
    final devices = await _platform.listDevices(
      deviceType: CameraMacOSDeviceType.video,
    );
    return devices.map(cameraDescriptionForMacosDevice).toList();
  }

  @override
  Future<void> init(int cameraIndex, CameraCaptureConfig config) async {
    final devices = await _platform.listDevices(
      deviceType: CameraMacOSDeviceType.video,
    );
    if (devices.isEmpty) {
      throw StateError('No cameras available');
    }
    final index = cameraIndex < devices.length ? cameraIndex : 0;
    final device = devices[index];

    CameraMacOSArguments? args;
    try {
      args = await _platform.initialize(
        deviceId: device.deviceId,
        cameraMacOSMode: CameraMacOSMode.video,
        enableAudio: false,
        resolution: macosResolutionFor(config.resolutionPreset),
        videoFormat: VideoFormat.mp4,
        // Capture unmirrored, like Media Foundation on Windows: the preview
        // is mirrored for display by CameraService.buildPreview and the
        // saved file by watermark_service's `hflip`, so the two stay
        // consistent. Letting the plugin mirror capture would double it.
        isVideoMirrored: false,
      );
    } catch (_) {
      // A half-opened session keeps the device claimed; release it so the
      // next attempt (settings restart / CAM-04 auto-reinit) can succeed.
      await _destroyQuietly();
      rethrow;
    }
    if (args == null || args.textureId == null) {
      await _destroyQuietly();
      throw StateError(
        'camera_macos returned no preview texture for "${device.deviceId}"',
      );
    }

    _controller = CameraMacOSController(args);
    _textureId = args.textureId;
    _previewSize = args.size;
    _cameraName = cameraDescriptionForMacosDevice(device).name;
    _initialized = true;
  }

  @override
  bool get isInitialized => _initialized && !(_controller?.isDestroyed ?? true);

  /// camera_macos reports no error state of its own; a session destroyed
  /// underneath us (device unplugged) is the failure CAM-04 recovers from.
  @override
  bool get hasError => _initialized && (_controller?.isDestroyed ?? false);

  @override
  bool get isRecordingVideo => _controller?.isRecording ?? false;

  @override
  double? get aspectRatio {
    final size = _previewSize;
    if (size == null || size.width <= 0 || size.height <= 0) return null;
    return size.width / size.height;
  }

  @override
  bool get canGrabFrames => isInitialized;

  @override
  String? get cameraName => _cameraName;

  @override
  Widget buildPreview() {
    final id = _textureId;
    if (id == null || !isInitialized) {
      return const SizedBox.shrink();
    }
    return Texture(textureId: id);
  }

  /// Writes straight to [targetPath] - the plugin removes any existing file
  /// there and creates the parent directory, so no post-stop move is needed.
  @override
  Future<void> startRecording(String targetPath) async {
    final controller = _controller;
    if (controller == null) {
      throw StateError('Camera not initialized');
    }
    final started = await controller.recordVideo(
      url: targetPath,
      enableAudio: false,
    );
    if (started != true) {
      throw StateError('camera_macos refused to start recording');
    }
  }

  @override
  Future<String?> stopRecording() async {
    final controller = _controller;
    if (controller == null) {
      throw StateError('Camera not initialized');
    }
    final file = await controller.stopRecording();
    return file?.url;
  }

  @override
  Future<GrabbedFrame?> grabFrame() async {
    final controller = _controller;
    if (controller == null || !isInitialized) {
      return null;
    }
    // Every call re-arms the idle teardown, so the stream lives exactly as
    // long as something keeps asking for frames.
    _streamIdleTimer?.cancel();
    _streamIdleTimer = Timer(_streamIdleTimeout, _stopImageStream);

    if (!_streaming) {
      _streaming = true;
      try {
        await controller.startImageStream(_onStreamedImage);
      } catch (_) {
        _streaming = false;
        return null;
      }
    }
    // Null until the first frame arrives - callers poll.
    return _latestFrame;
  }

  void _onStreamedImage(CameraImageData? image) {
    if (image == null) return;
    final packed = packBgraRows(
      image.bytes,
      image.width,
      image.height,
      image.bytesPerRow,
    );
    if (packed == null) return;
    _latestFrame = GrabbedFrame(
      bytes: packed,
      width: image.width,
      height: image.height,
    );
  }

  void _stopImageStream() {
    _streamIdleTimer?.cancel();
    _streamIdleTimer = null;
    _latestFrame = null;
    if (!_streaming) return;
    _streaming = false;
    // Fire-and-forget: a failed teardown must not break the scan loop.
    _controller?.stopImageStream().catchError((_) {});
  }

  @override
  Future<void> dispose() async {
    _stopImageStream();
    _initialized = false;
    _textureId = null;
    _previewSize = null;
    _cameraName = null;
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      await controller.destroy();
    }
  }

  Future<void> _destroyQuietly() async {
    try {
      await _platform.destroy();
    } catch (_) {
      // Releasing a device that never fully opened is best-effort.
    }
  }

  @override
  bool get supportsPictureControls => false;

  /// camera_macos exposes neither a frame-rate nor a bitrate knob (it
  /// derives encoder settings from AVOutputSettingsAssistant), so both
  /// settings are persisted for parity but not applied.
  @override
  List<String> get unsupportedCaptureSettings => const ['frame rate', 'bitrate'];
}
