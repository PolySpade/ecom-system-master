/// Camera Service - thin wrapper around CameraController.
///
/// Behavioral port of ecom-py/camera_handler.py's lifecycle semantics
/// (state flags, guard exceptions, result shape, logging) - NOT its
/// threading implementation. The native plugin behind [CameraBackend] owns
/// frame capture/encoding (Media Foundation on Windows, AVFoundation on
/// macOS); this class only drives the backend's start/stop API and manages
/// file placement + bookkeeping.
///
/// Everything platform-specific lives in [CameraBackend] - this class must
/// stay free of `Platform` branches so both platforms share one tested
/// lifecycle.
///
/// CAM-04: a periodic health monitor detects a failed/disconnected camera
/// (controller error state) and reinitializes it with a cooldown and
/// non-reentrant guard, porting _try_reinitialize_camera's behavior
/// (consecutive-failure counter, 5s cooldown, no app restart).
library;

import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart' show CameraDescription, ResolutionPreset;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import 'camera_backend.dart';
import 'camera_controls.dart';
import 'camera_frame_tap.dart';
import 'file_paths.dart';
import 'logger.dart';

// Re-exported so callers keep importing capture types and the resolution
// mapping from camera_service.dart, as they did before the backend split.
export 'camera_backend.dart'
    show CameraBackend, CameraCaptureConfig, resolutionPresetFor;

/// Result returned by [CameraService.stopRecording].
class StopRecordingResult {
  const StopRecordingResult({
    required this.filename,
    required this.duration,
    required this.fileSizeMb,
    required this.labelFolder,
    required this.videoPath,
    required this.barcode,
    required this.label,
    required this.startTime,
  });

  /// Basename of the saved video file.
  final String filename;

  /// Whole seconds elapsed between start and stop.
  final int duration;

  /// File size in megabytes, rounded to 2 decimal places.
  final double fileSizeMb;

  /// The label folder the video was saved under (e.g. "Normal").
  final String labelFolder;

  /// Full path of the saved video file (input to the post-save watermark
  /// step, and later the Phase-3 compression queue).
  final String videoPath;

  /// Normalized barcode the recording was tagged with.
  final String barcode;

  /// The Video Label the recording was started with.
  final String label;

  /// When the recording started (seeds the watermark's running timestamp).
  final DateTime startTime;
}

/// Thin wrapper around [CameraController]: init, start/stop recording,
/// preview, current-recording-state getters, and auto-reinit (CAM-04).
class CameraService {
  /// [backend] defaults to the host platform's capture driver
  /// ([createCameraBackend]); tests inject a fake instead of a real camera.
  CameraService(
    this._videoStoragePath,
    this._logger, {
    CameraBackend? backend,
  }) : _backend = backend ?? createCameraBackend();

  final String _videoStoragePath;
  final Logger _logger;
  final CameraBackend _backend;

  DateTime? _recordingStartTime;
  String? _currentFilename;
  String? _currentLabel;
  String? _currentLabelFolder;
  String? _currentBarcode;
  String? _targetVideoPath;

  // CAM-04 auto-reinit state (ports camera_handler.py's counters).
  int _cameraIndex = 0;
  ResolutionPreset _resolutionPreset = ResolutionPreset.high;
  int? _fps;
  int? _videoBitrate;

  /// Exposure/gain/brightness to (re)apply to the device (SET-04). Kept
  /// across reinits so a settings-driven restart or a CAM-04 auto-recovery
  /// restores the operator's picture controls.
  CameraControlValues? _controlValues;

  /// Raw plugin name of the initialized camera (on Windows this embeds the
  /// device path used to find the same device through DirectShow).
  String? _currentCameraName;
  int _consecutiveFailures = 0;
  DateTime? _lastReinitTime;
  bool _reinitInProgress = false;
  Timer? _healthTimer;
  bool _disposed = false;

  /// Cooldown between reinitialization attempts (matches ecom-py's 5.0s).
  static const Duration reinitCooldown = Duration(seconds: 5);

  /// Health-check polling interval.
  static const Duration _healthCheckInterval = Duration(seconds: 2);

  /// Invoked whenever camera availability changes (reinit started/finished)
  /// so the UI can rebuild the preview/status.
  void Function()? onCameraStateChanged;

  /// Invoked when an in-progress recording had to be force-stopped because
  /// the camera failed; carries the salvage result (the video file was
  /// saved) so the UI can complete the DB transaction.
  void Function(StopRecordingResult result)? onRecordingSalvaged;

  /// Basename of the in-progress recording; null when idle. Single source
  /// of truth for the RECORDING overlay.
  String? get currentFilename => _currentFilename;

  /// Label of the in-progress recording; null when idle.
  String? get currentLabel => _currentLabel;

  /// Barcode of the in-progress recording; null when idle.
  String? get currentBarcode => _currentBarcode;

  /// Start time of the in-progress recording; null when idle. Drives the
  /// main window's MM:SS duration ticker (UI-01).
  DateTime? get recordingStartTime => _recordingStartTime;

  /// Whether a recording is currently in progress.
  bool get isRecording => _backend.isRecordingVideo;

  /// Whether preview frames can be grabbed right now - the gate for the
  /// camera-scan button.
  bool get canGrabFrames => _backend.canGrabFrames;

  /// Latest preview frame for barcode decoding, or null when none is
  /// available right now. Never throws (callers poll it).
  Future<GrabbedFrame?> grabFrame() => _backend.grabFrame();

  /// Whether this platform's backend can apply exposure/gain/brightness
  /// (Windows DirectShow only).
  bool get supportsPictureControls => _backend.supportsPictureControls;

  /// Capture settings this platform's backend persists but cannot apply
  /// (for the Settings screen's notes). Empty when everything applies.
  List<String> get unsupportedCaptureSettings =>
      _backend.unsupportedCaptureSettings;

  /// Whether the periodic health monitor is currently running (CAM-04).
  bool get healthMonitorRunning => _healthTimer != null;

  /// Whether the camera is initialized and error-free.
  bool get isCameraHealthy => _backend.isInitialized && !_backend.hasError;

  /// The initialized preview's aspect ratio (width / height), used by
  /// main_screen.dart to keep the preview's proportions correct while it
  /// scales with window resizing (CAM-02). Falls back to a common 4:3
  /// webcam ratio if the controller isn't initialized yet.
  double get aspectRatio => _backend.aspectRatio ?? 4 / 3;

  /// Returns the list of cameras available on this machine, in the index
  /// order the `camera.index` setting selects from. Enumeration does not
  /// open a device, so this is safe to call while a camera is in use.
  static Future<List<CameraDescription>> listCameras() {
    return createCameraBackend().listCameras();
  }

  /// Initializes the camera at [cameraIndex]. Must be called before
  /// [buildPreview] or [startRecording]. [resolutionPreset] maps the
  /// configured resolution onto the plugin's preset ladder (see
  /// [resolutionPresetFor]); [fps] and [videoBitrate] (bits/second) cap the
  /// capture rate and the Media Foundation encoder's bitrate - without an
  /// explicit bitrate the camera encodes at ~15-19 Mbit/s. All values are
  /// remembered so the CAM-04 auto-reinit path restores the same
  /// configuration.
  Future<void> init(
    int cameraIndex, {
    ResolutionPreset resolutionPreset = ResolutionPreset.high,
    int? fps,
    int? videoBitrate,
  }) async {
    _cameraIndex = cameraIndex;
    _resolutionPreset = resolutionPreset;
    _fps = fps;
    _videoBitrate = videoBitrate;
    await _backend.init(
      cameraIndex,
      CameraCaptureConfig(
        resolutionPreset: resolutionPreset,
        fps: fps,
        videoBitrate: videoBitrate,
      ),
    );
    _currentCameraName = _backend.cameraName;
    _consecutiveFailures = 0;
    // A settings-driven reinitialize() goes through dispose(); clear the
    // flag so the health monitor resumes watching the new controller.
    _disposed = false;
    _applyStoredControls();
    onCameraStateChanged?.call();
  }

  /// Stores [values] and pushes them to the camera driver right away when
  /// one is initialized (DirectShow property sets - the change shows up on
  /// the live preview immediately, no restart needed). Re-applied
  /// automatically after every reinit, including CAM-04 auto-recovery.
  /// Returns the per-property report, or null when no camera is available.
  String? applyControls(CameraControlValues values) {
    _controlValues = values;
    return _applyStoredControls();
  }

  String? _applyStoredControls() {
    final values = _controlValues;
    final cameraName = _currentCameraName;
    if (values == null || cameraName == null || !_backend.isInitialized) {
      return null;
    }
    if (!_backend.supportsPictureControls) {
      // macOS (AVFoundation): the values stay stored for parity and for a
      // later Windows run, but there is no driver-level property set to
      // push them to. Logged once per (re)init, not per settings change.
      _logger.info(
        'Camera picture controls are not supported on this platform '
        '(stored: $values)',
      );
      return null;
    }
    try {
      final report = applyCameraControls(cameraName, values);
      _logger.info('Camera controls applied: $report');
      return report;
    } catch (e) {
      _logger.warning('Could not apply camera controls ($values): $e');
      return null;
    }
  }

  /// Starts the periodic camera health monitor (CAM-04). Safe to call more
  /// than once.
  void startHealthMonitor() {
    _healthTimer ??= Timer.periodic(
      _healthCheckInterval,
      (_) => _checkCameraHealth(),
    );
  }

  /// Stops the health monitor.
  void stopHealthMonitor() {
    _healthTimer?.cancel();
    _healthTimer = null;
  }

  Future<void> _checkCameraHealth() async {
    if (_disposed || _reinitInProgress) return;

    if (isCameraHealthy) {
      _consecutiveFailures = 0;
      return;
    }

    _consecutiveFailures++;
    final last = _lastReinitTime;
    if (last != null && DateTime.now().difference(last) < reinitCooldown) {
      return; // Cooldown between reinit attempts (matches ecom-py).
    }
    _logger.warning(
      'Camera unhealthy ($_consecutiveFailures consecutive checks), '
      'attempting reinit...',
    );
    await _tryReinitializeCamera();
  }

  /// Attempts to reinitialize the camera after failures. Non-reentrant with
  /// a cooldown, porting ecom-py's _try_reinitialize_camera.
  Future<void> _tryReinitializeCamera() async {
    if (_reinitInProgress) return; // Another reinit in progress.
    _reinitInProgress = true;

    try {
      _lastReinitTime = DateTime.now();
      _logger.info('Attempting camera reinitialization...');

      // Salvage an in-progress recording if any - never lose the video.
      if (isRecording) {
        _logger.warning(
          'Camera failed while recording - attempting to salvage '
          'in-progress video',
        );
        try {
          final result = await stopRecording(stopMethod: 'camera_failure');
          onRecordingSalvaged?.call(result);
        } catch (e) {
          _logger.error('Could not salvage in-progress recording: $e');
          _clearRecordingState();
        }
      }

      // Release the existing camera.
      onCameraStateChanged?.call();
      try {
        await _backend.dispose();
      } catch (_) {
        // Disposal failures on a dead device are expected.
      }

      await init(
        _cameraIndex,
        resolutionPreset: _resolutionPreset,
        fps: _fps,
        videoBitrate: _videoBitrate,
      );
      _logger.info('Camera reinitialized successfully');
    } catch (e) {
      _logger.warning(
        'Camera reinitialization failed - device may be disconnected: $e',
      );
    } finally {
      _reinitInProgress = false;
      onCameraStateChanged?.call();
    }
  }

  /// Attempts per settings-driven [reinitialize]. Media Foundation can
  /// report the device busy ("Hardware MFT failed to start streaming...")
  /// for a few seconds after the old controller is released; retrying
  /// bridges that window so Save & Apply usually succeeds immediately.
  static const int reinitAttempts = 3;

  /// Delay between [reinitialize] attempts.
  static const Duration reinitRetryDelay = Duration(seconds: 1);

  /// Releases the current controller and re-runs [init] - the async camera
  /// restart used after capture-affecting settings change (SET-08),
  /// mirroring ecom-py CameraHandler.reinitialize(). Throws a [StateError]
  /// if called while recording.
  ///
  /// Init is retried up to [reinitAttempts] times (device-busy bridge), and
  /// the health monitor is restarted even when every attempt fails - [init]
  /// stores the new settings before it can throw, so the monitor's periodic
  /// retry brings the camera back with the NEW configuration as soon as the
  /// device frees up (no app restart required).
  Future<void> reinitialize(
    int cameraIndex, {
    ResolutionPreset resolutionPreset = ResolutionPreset.high,
    int? fps,
    int? videoBitrate,
  }) async {
    if (isRecording) {
      throw StateError('Cannot reinitialize while recording');
    }
    _logger.info('Reinitializing camera (index $cameraIndex)');
    final monitorWasRunning = _healthTimer != null;
    try {
      await dispose();
      // Not disposed-for-good: the health monitor must keep watching this
      // service (dispose() set the flag that suspends it).
      _disposed = false;
      for (var attempt = 1; ; attempt++) {
        try {
          await init(
            cameraIndex,
            resolutionPreset: resolutionPreset,
            fps: fps,
            videoBitrate: videoBitrate,
          );
          break;
        } catch (e) {
          if (attempt >= reinitAttempts) rethrow;
          _logger.warning(
            'Camera reinit attempt $attempt/$reinitAttempts failed ($e), '
            'retrying...',
          );
          await Future<void>.delayed(reinitRetryDelay);
        }
      }
      _logger.info('Camera reinitialized');
    } finally {
      if (monitorWasRunning) {
        startHealthMonitor();
      }
    }
  }

  /// Returns the live camera preview widget. [init] must have completed.
  ///
  /// Mirrored horizontally so the preview feels natural to an operator
  /// standing in front of the camera (like a mirror/webcam-chat view).
  /// This is purely a display transform - it does not affect what gets
  /// written to the recorded file; the saved video is separately mirrored
  /// via the `hflip` ffmpeg filter in watermark_service.dart's
  /// buildRecordingPostFilter so the two stay visually consistent.
  Widget buildPreview() {
    if (!_backend.isInitialized) {
      return const SizedBox.shrink();
    }
    return Transform.flip(
      flipX: true,
      child: _backend.buildPreview(),
    );
  }

  /// Starts recording, tagging the resulting file with [barcode] and
  /// [label]. Throws a [StateError] if already recording (matches
  /// ecom-py's "Already recording" guard). Returns the full video path.
  Future<String> startRecording(
    String barcode, {
    String label = 'Normal (Standard)',
  }) async {
    if (!_backend.isInitialized) {
      throw StateError('Camera not initialized');
    }
    if (isRecording) {
      throw StateError('Already recording');
    }

    final labelFolder = labelFolderName(label);
    final videoPath = buildVideoPath(_videoStoragePath, barcode, labelFolder);

    try {
      await _backend.startRecording(videoPath);

      _currentFilename = p.basename(videoPath);
      _currentLabel = label;
      _currentLabelFolder = labelFolder;
      _currentBarcode = barcode;
      _targetVideoPath = videoPath;
      _recordingStartTime = DateTime.now();

      _logger.info(
        'Started recording: $_currentFilename (Label: $label)',
      );
      return videoPath;
    } catch (e) {
      _clearRecordingState();
      _logger.error('Error starting recording: $e');
      rethrow;
    }
  }

  /// Stops the in-progress recording, moving the backend's output file to
  /// the target `videos/YYYY-MM-DD/<Label>/...mp4` path when the backend
  /// wrote it elsewhere. Throws a [StateError] if not currently recording.
  /// Clears [currentFilename]/[currentLabel].
  Future<StopRecordingResult> stopRecording({
    required String stopMethod,
  }) async {
    if (!isRecording) {
      throw StateError('Not currently recording');
    }

    try {
      final writtenPath = await _backend.stopRecording();

      final filename = _currentFilename!;
      final labelFolder = _currentLabelFolder ?? 'Normal';
      final label = _currentLabel ?? 'Normal (Standard)';
      final barcode = _currentBarcode ?? '';
      final targetPath = _targetVideoPath!;
      final startTime = _recordingStartTime!;

      // Move the backend's output file to the target path if it wrote
      // elsewhere (camera_windows picks its own file; camera_macos writes
      // straight to the target). Rename first (instant on the same volume -
      // keeps the save non-blocking, REC-04); fall back to copy+delete
      // across volumes.
      if (writtenPath != null && writtenPath != targetPath) {
        final sourceFile = File(writtenPath);
        if (await sourceFile.exists()) {
          try {
            await sourceFile.rename(targetPath);
          } on FileSystemException {
            await sourceFile.copy(targetPath);
            await sourceFile.delete();
          }
        }
      }

      final duration = DateTime.now().difference(startTime).inSeconds;
      final savedFile = File(targetPath);
      final sizeBytes = savedFile.existsSync() ? savedFile.lengthSync() : 0;
      final fileSizeMb =
          double.parse((sizeBytes / (1024 * 1024)).toStringAsFixed(2));

      _logger.info(
        'Stopped recording: $filename (${duration}s, '
        '${fileSizeMb.toStringAsFixed(2)}MB) in $labelFolder',
      );

      _clearRecordingState();

      return StopRecordingResult(
        filename: filename,
        duration: duration,
        fileSizeMb: fileSizeMb,
        labelFolder: labelFolder,
        videoPath: targetPath,
        barcode: barcode,
        label: label,
        startTime: startTime,
      );
    } catch (e) {
      _logger.error('Error stopping recording: $e');
      rethrow;
    }
  }

  void _clearRecordingState() {
    _currentFilename = null;
    _currentLabel = null;
    _currentLabelFolder = null;
    _currentBarcode = null;
    _targetVideoPath = null;
    _recordingStartTime = null;
  }

  /// Releases the camera and stops the health monitor.
  Future<void> dispose() async {
    _disposed = true;
    stopHealthMonitor();
    await _backend.dispose();
  }
}
